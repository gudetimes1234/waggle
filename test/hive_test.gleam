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

// A run knows its id.
pub fn run_knows_its_id_test() {
  let bees = memory_hive(60_000)
  let assert Ok(a) = hive.wake(bees, "a")
  assert waggle.id(a) == "a"

  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(numbered) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(seven) = hive.wake(numbered, 7)
  assert waggle.id(seven) == "7"
}

// A run with nothing to do stops, and waking it again replays its log.
pub fn idle_run_stops_and_wakes_with_its_state_test() {
  let bees = memory_hive(50)
  let assert Ok(_) = hive.append(bees, "a", 2)
  let assert Ok(_) = hive.append(bees, "a", 3)
  let assert Ok(run) = hive.wake(bees, "a")
  assert waggle.snapshot(run) == Ok(5)

  process.sleep(200)
  assert hive.awake(bees) == 0

  let assert Ok(woken) = hive.wake(bees, "a")
  assert waggle.pid(woken) != waggle.pid(run)
  assert waggle.snapshot(woken) == Ok(5)
  assert waggle.n(woken) == Ok(2)
}

// A killed run is restarted by the supervisor with the same state, and the
// other runs keep going untouched.
pub fn crashed_run_restarts_alone_test() {
  let bees = memory_hive(60_000)
  let assert Ok(_) = hive.append(bees, "a", 2)
  let assert Ok(_) = hive.append(bees, "a", 3)
  let assert Ok(_) = hive.append(bees, "b", 7)
  let assert Ok(a) = hive.wake(bees, "a")
  let assert Ok(b) = hive.wake(bees, "b")
  let _ = waggle.snapshot(a)

  process.kill(waggle.pid(a))

  let assert Ok(restarted) = hive.wake(bees, "a")
  assert waggle.pid(restarted) != waggle.pid(a)
  assert waggle.snapshot(restarted) == Ok(5)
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
    let assert Ok(_) = hive.append(bees, id, 1)
    let assert Ok(_) = hive.append(bees, id, 2)
  })
  assert hive.awake(bees) == 1000

  list.take(ids, 100)
  |> list.each(fn(id) {
    let assert Ok(run) = hive.wake(bees, id)
    let _ = waggle.snapshot(run)
    process.kill(waggle.pid(run))
  })
  list.each(ids, fn(id) {
    let assert Ok(_) = hive.append(bees, id, 4)
  })

  list.each(ids, fn(id) {
    let assert Ok(run) = hive.wake(bees, id)
    assert waggle.snapshot(run) == Ok(7)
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
      let assert Ok(_) = hive.append(bees, "at://did:plc:a/post/1", 2)
      let assert Ok(_) = hive.append(bees, "at://did:plc:a/post/1", 3)
      let assert Ok(run) = hive.wake(bees, "at://did:plc:a/post/1")
      process.send(handoff, waggle.snapshot(run))
      process.sleep(10_000)
    })
  let assert Ok(Ok(5)) = process.receive(handoff, 2000)
  process.kill(owner)
  process.sleep(50)

  let assert Ok(bees) = hive.new(disk.logs(dir), fn(_) { 0 }, sum) |> hive.start
  let assert Ok(run) = hive.wake(bees, "at://did:plc:a/post/1")
  assert waggle.snapshot(run) == Ok(5)
}

// An `apply` that crashes on an event crashes the run on every replay too.
fn sum_or_crash(state: Int, event: Int) -> Int {
  case event {
    -1 -> panic as "a poison event"
    _ -> state + event
  }
}

// A hive whose supervisor gives up stops, and the process that started it
// carries on: calls return errors instead of crashing the caller.
pub fn hive_giving_up_does_not_kill_the_caller_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum_or_crash)
    |> hive.restart_tolerance(intensity: 2, period: 5)
    |> hive.append_retries(0)
    |> hive.start
  let assert Ok(2) = hive.append(bees, "fine", 2)
  assert hive.is_running(bees)

  // The poison event is in the log before `apply` crashes on it, so every
  // restart crashes again, and the supervisor gives up after two.
  let assert Error(_) = hive.append(bees, "poisoned", -1)
  process.sleep(100)

  assert !hive.is_running(bees)
  assert hive.awake(bees) == 0
  assert hive.wake(bees, "fine") == Error(waggle.HiveStopped)
  assert hive.append(bees, "fine", 3) == Error(waggle.HiveStopped)
  assert hive.get(bees, "fine") == Error(waggle.HiveStopped)
  let assert Error(waggle.HiveStopped) = hive.subscribe(bees, "fine")
}

// The restart limit is the one given: a hive allowed many restarts survives
// a run crashing several times.
pub fn restart_tolerance_is_respected_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum)
    |> hive.restart_tolerance(intensity: 20, period: 5)
    |> hive.start
  list.each([1, 2, 3, 4, 5], fn(_) {
    let assert Ok(run) = hive.wake(bees, "a")
    process.kill(waggle.pid(run))
    let assert Ok(_) = hive.get(bees, "a")
  })
  assert hive.is_running(bees)
}

// A process that crashes takes the hive it started down with it, as a link
// would.
pub fn hive_stops_with_a_crashed_owner_test() {
  let handoff = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.send(handoff, memory_hive(60_000))
      process.sleep(60_000)
    })
  let assert Ok(bees) = process.receive(handoff, 1000)
  let assert Ok(_) = hive.append(bees, "a", 1)
  process.kill(owner)
  process.sleep(50)
  assert !hive.is_running(bees)
}

// A process that returns normally leaves its hive running.
pub fn hive_outlives_an_owner_that_returns_test() {
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() { process.send(handoff, memory_hive(60_000)) })
  let assert Ok(bees) = process.receive(handoff, 1000)
  process.sleep(50)
  assert hive.is_running(bees)
  let assert Ok(1) = hive.append(bees, "a", 1)
}

// `stop` stops the hive on purpose; calls say so afterwards.
pub fn stop_stops_the_hive_test() {
  let bees = memory_hive(60_000)
  let assert Ok(1) = hive.append(bees, "a", 1)
  hive.stop(bees)
  assert !hive.is_running(bees)
  assert hive.awake(bees) == 0
  assert hive.append(bees, "a", 1) == Error(waggle.HiveStopped)
}

// The timeouts are the hive's own: a wake that takes longer than the wake
// timeout says NoReply.
pub fn wake_timeout_is_respected_test() {
  let slow_log =
    waggle.new_log(
      read: fn() {
        process.sleep(300)
        Ok(waggle.Contents(events: [], skipped: []))
      },
      write: fn(_) { Ok(Nil) },
    )
  let assert Ok(bees) =
    hive.new(fn(_) { slow_log }, fn(_) { 0 }, sum)
    |> hive.wake_timeout(50)
    |> hive.start
  assert hive.wake(bees, "a") == Error(waggle.NoReply)
}

// `events` reads an id's log without waking its run.
pub fn events_reads_without_waking_test() {
  let bees = memory_hive(30)
  let assert Ok(_) = hive.append(bees, "a", 2)
  let assert Ok(_) = hive.append(bees, "a", 3)
  process.sleep(150)
  assert hive.awake(bees) == 0

  let assert Ok(events) = hive.events(bees, "a")
  assert list.map(events, fn(logged) { #(logged.n, logged.event) })
    == [#(1, 2), #(2, 3)]
  assert hive.awake(bees) == 0
  assert waggle.fold(events, 0, sum) == 5
}

// A log that can't be read: the run doesn't start, and the error says why.
pub fn unreadable_log_is_an_error_test() {
  let broken =
    waggle.new_log(
      read: fn() { Error(waggle.ReadFailed("disk on fire")) },
      write: fn(_) { Ok(Nil) },
    )
  let assert Ok(bees) =
    hive.new(fn(_) { broken }, fn(_) { 0 }, sum) |> hive.start
  let assert Error(waggle.StartFailed(reason)) = hive.wake(bees, "a")
  assert reason == "couldn't read the log: read failed: disk on fire"
  assert waggle.start(broken, 0, sum)
    == Error(waggle.StartFailed(
      "couldn't read the log: read failed: disk on fire",
    ))
}

// A log that refuses a write: the append says so and nothing is applied.
pub fn refused_write_is_an_error_test() {
  let full =
    waggle.new_log(
      read: fn() { Ok(waggle.Contents(events: [], skipped: [])) },
      write: fn(_) { Error(waggle.WriteFailed("disk full")) },
    )
  let assert Ok(run) = waggle.start(full, 0, sum)
  assert waggle.append_confirmed(run, 2, 1000)
    == Error(waggle.LogFailed(waggle.WriteFailed("disk full")))
  assert waggle.snapshot(run) == Ok(0)
  assert waggle.n(run) == Ok(0)
}
