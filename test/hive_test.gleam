import gleam/erlang/process
import gleam/int
import gleam/list
import waggle
import waggle/disk
import waggle/hive

fn sum(state: Int, event: Int) -> Int {
  state + event
}

fn memory_hive(idle_ms: Int) {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum) |> hive.idle_after(idle_ms) |> hive.start
  bees
}

// The same id gives the same run; another id gives another.
pub fn one_run_per_id_test() {
  let bees = memory_hive(60_000)
  let assert Ok(a) = hive.wake(bees, "a")
  let assert Ok(again) = hive.wake(bees, "a")
  let assert Ok(b) = hive.wake(bees, "b")

  assert waggle.pid(a) == waggle.pid(again)
  assert waggle.pid(a) != waggle.pid(b)
  assert hive.awake(bees) == 2
}

// A run with nothing to do stops, and waking it again replays its log.
pub fn idle_run_stops_and_wakes_with_its_state_test() {
  let bees = memory_hive(50)
  let assert Ok(Nil) = hive.append(bees, "a", 2)
  let assert Ok(Nil) = hive.append(bees, "a", 3)
  let assert Ok(run) = hive.wake(bees, "a")
  assert waggle.snapshot(run) == 5

  process.sleep(200)
  assert hive.awake(bees) == 0

  let assert Ok(woken) = hive.wake(bees, "a")
  assert waggle.pid(woken) != waggle.pid(run)
  assert waggle.snapshot(woken) == 5
}

// A killed run is restarted by the supervisor with the same state, and the
// other runs keep going untouched.
pub fn crashed_run_restarts_alone_test() {
  let bees = memory_hive(60_000)
  let assert Ok(Nil) = hive.append(bees, "a", 2)
  let assert Ok(Nil) = hive.append(bees, "a", 3)
  let assert Ok(Nil) = hive.append(bees, "b", 7)
  let assert Ok(a) = hive.wake(bees, "a")
  let assert Ok(b) = hive.wake(bees, "b")
  let _ = waggle.snapshot(a)

  process.kill(waggle.pid(a))

  let assert Ok(restarted) = hive.wake(bees, "a")
  assert waggle.pid(restarted) != waggle.pid(a)
  assert waggle.snapshot(restarted) == 5
  let assert Ok(still_b) = hive.wake(bees, "b")
  assert waggle.pid(still_b) == waggle.pid(b)
}

// A thousand runs at once, a hundred of them killed mid-flight: every run
// ends with the state its events add up to.
pub fn a_thousand_runs_and_a_hundred_kills_test() {
  let bees = memory_hive(60_000)
  let ids =
    list.repeat(Nil, 1000)
    |> list.index_map(fn(_, i) { int.to_string(i) })
  list.each(ids, fn(id) {
    let assert Ok(Nil) = hive.append(bees, id, 1)
    let assert Ok(Nil) = hive.append(bees, id, 2)
  })
  assert hive.awake(bees) == 1000

  list.take(ids, 100)
  |> list.each(fn(id) {
    let assert Ok(run) = hive.wake(bees, id)
    let _ = waggle.snapshot(run)
    process.kill(waggle.pid(run))
  })
  list.each(ids, fn(id) {
    let assert Ok(Nil) = hive.append(bees, id, 4)
  })

  list.each(ids, fn(id) {
    let assert Ok(run) = hive.wake(bees, id)
    assert waggle.snapshot(run) == 7
  })
  assert hive.awake(bees) == 1000
}

// With logs on disk, a whole new hive (a new program, as far as the runs can
// tell) picks up where the old one stopped.
pub fn disk_hive_survives_the_hive_stopping_test() {
  let dir =
    "build/waggle-test/hive-" <> int.to_string(int.random(1_000_000_000))
  let handoff = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let assert Ok(bees) =
        hive.new(disk.logs(dir), fn(_) { 0 }, sum) |> hive.start
      let assert Ok(Nil) = hive.append(bees, "at://did:plc:a/post/1", 2)
      let assert Ok(Nil) = hive.append(bees, "at://did:plc:a/post/1", 3)
      let assert Ok(run) = hive.wake(bees, "at://did:plc:a/post/1")
      process.send(handoff, waggle.snapshot(run))
      process.sleep(10_000)
    })
  let assert Ok(5) = process.receive(handoff, 2000)
  process.kill(owner)
  process.sleep(50)

  let assert Ok(bees) = hive.new(disk.logs(dir), fn(_) { 0 }, sum) |> hive.start
  let assert Ok(run) = hive.wake(bees, "at://did:plc:a/post/1")
  assert waggle.snapshot(run) == 5
}
