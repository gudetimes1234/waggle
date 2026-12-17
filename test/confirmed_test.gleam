import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/set.{type Set}
import waggle.{Applied, Current}
import waggle/hive

fn sum(state: Int, event: Int) -> Int {
  state + event
}

// Start a run from a helper process, so killing it doesn't take the test
// down through the link.
fn unlinked_run(log: waggle.Log(Int)) -> waggle.Run(Int, Int) {
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(run) = waggle.start(log, 0, sum)
    process.send(handoff, run)
    process.sleep(60_000)
  })
  let assert Ok(run) = process.receive(handoff, 1000)
  run
}

fn count(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..count(from + 1, to)]
  }
}

fn memory_hive(idle_ms: Int) {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum) |> hive.idle_after(idle_ms) |> hive.start
  bees
}

// ---------------------------------------------------------------- append

// A confirmed append answers with the state after the event, and the event
// is in the log by then.
pub fn append_confirmed_returns_the_state_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  assert waggle.append_confirmed(run, 2, 1000) == Ok(2)
  assert waggle.append_confirmed(run, 3, 1000) == Ok(5)
  assert log.read() == [2, 3]
}

// An append to a run that has died is an error, not a silent drop.
pub fn append_confirmed_to_a_dead_run_is_an_error_test() {
  let assert Ok(log) = waggle.start_log()
  let run = unlinked_run(log)
  process.kill(waggle.pid(run))
  process.sleep(10)

  let assert Error(waggle.RunDown(_)) = waggle.append_confirmed(run, 2, 1000)
  let assert Error(waggle.RunDown(_)) = waggle.snapshot_within(run, 1000)
}

// A run that doesn't answer in time gives NoReply.
pub fn append_confirmed_times_out_test() {
  let assert Ok(log) = waggle.start_log()
  let slow = fn(state: Int, event: Int) {
    process.sleep(200)
    state + event
  }
  let assert Ok(run) = waggle.start(log, 0, slow)
  assert waggle.append_confirmed(run, 2, 20) == Error(waggle.NoReply)
}

// A hive run killed between the wake and the append: the append goes to the
// run that replaced it.
pub fn hive_run_killed_before_the_append_retries_on_the_next_test() {
  let bees = memory_hive(60_000)
  let assert Ok(2) = hive.append(bees, "a", 2)
  let assert Ok(run) = hive.wake(bees, "a")
  process.kill(waggle.pid(run))

  // The old handle: confirmed calls find the replacement themselves.
  assert waggle.append_confirmed(run, 3, 1000) == Ok(5)
  assert hive.get(bees, "a") == Ok(5)
  let assert Ok(now) = hive.wake(bees, "a")
  assert waggle.pid(now) != waggle.pid(run)
}

// A hive run that stopped for idleness is woken by a confirmed append on its
// old handle.
pub fn hive_run_stopped_idle_is_woken_by_a_confirmed_append_test() {
  let bees = memory_hive(30)
  let assert Ok(run) = hive.wake(bees, "a")
  let assert Ok(2) = waggle.append_confirmed(run, 2, 1000)
  process.sleep(150)
  assert hive.awake(bees) == 0

  assert waggle.append_confirmed(run, 3, 1000) == Ok(5)
}

type Seen {
  Seen(ids: Set(Int), total: Int)
}

fn sum_once(state: Seen, event: #(Int, Int)) -> Seen {
  case set.contains(state.ids, event.0) {
    True -> state
    False -> Seen(set.insert(state.ids, event.0), state.total + event.1)
  }
}

// The run is killed at random moments while 200 events are appended. Every
// append that was confirmed is in the state, and an append retried until it
// is confirmed counts once, because `apply` skips repeated ids.
pub fn appends_survive_a_run_killed_at_random_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { Seen(set.new(), 0) }, sum_once) |> hive.start
  let assert Ok(_) = hive.append(bees, "a", #(0, 0))

  let killer = process.spawn_unlinked(fn() { kill_now_and_then(bees, "a", 40) })

  let ids = count(1, 200)
  list.each(ids, fn(id) { append_until_confirmed(bees, id, 20) })
  process.kill(killer)

  let assert Ok(state) = hive.get(bees, "a")
  assert state.total == 200
  assert set.size(state.ids) == 201
}

fn kill_now_and_then(
  bees: hive.Hive(String, Seen, #(Int, Int)),
  id: String,
  times: Int,
) -> Nil {
  case times {
    0 -> Nil
    _ -> {
      process.sleep(int.random(5))
      case hive.wake(bees, id) {
        Ok(run) -> process.kill(waggle.pid(run))
        Error(_) -> Nil
      }
      kill_now_and_then(bees, id, times - 1)
    }
  }
}

fn append_until_confirmed(
  bees: hive.Hive(String, Seen, #(Int, Int)),
  id: Int,
  tries: Int,
) -> Nil {
  case hive.append(bees, "a", #(id, 1)) {
    Ok(state) -> {
      // Confirmed means it is in the state now.
      assert set.contains(state.ids, id)
      Nil
    }
    Error(_) if tries > 0 -> append_until_confirmed(bees, id, tries - 1)
    Error(_) -> panic as { "never confirmed: " <> int.to_string(id) }
  }
}

// ---------------------------------------------------------------- follow

// `follow` gives the state it starts from and every step after it, with
// nothing between them, even while another process appends all along.
pub fn follow_misses_nothing_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let appender =
    process.spawn(fn() {
      list.each(count(1, 500), fn(_) { waggle.append(run, 1) })
    })
  process.sleep(1)
  let assert Ok(#(n, state, updates)) = waggle.follow(run, 1000)
  assert state == n

  // Every update follows on from the last, up to the 500th event.
  expect_applied_from(updates, n + 1, 500)
  let _ = appender
  Nil
}

fn expect_applied_from(
  updates: process.Subject(waggle.Update(Int, Int)),
  n: Int,
  last: Int,
) -> Nil {
  case n > last {
    True -> Nil
    False -> {
      let assert Ok(Applied(n: got, event: 1, state:)) =
        process.receive(updates, 1000)
      assert got == n
      assert state == n
      expect_applied_from(updates, n + 1, last)
    }
  }
}

// `n` counts replayed events too, so it carries on across runs on one log.
pub fn follow_counts_replayed_events_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(_) = waggle.append_confirmed(run, 2, 1000)
  let assert Ok(_) = waggle.append_confirmed(run, 3, 1000)

  let assert Ok(again) = waggle.start(log, 0, sum)
  let assert Ok(#(2, 5, updates)) = waggle.follow(again, 1000)
  let assert Ok(12) = waggle.append_confirmed(again, 7, 1000)
  assert process.receive(updates, 1000) == Ok(Applied(3, 7, 12))
}

// ---------------------------------------------------------------- hive

// A hive subscription carries on through a crash: the new run sends its
// current state, then each step.
pub fn hive_subscription_survives_a_crash_test() {
  let bees = memory_hive(60_000)
  let assert Ok(2) = hive.append(bees, "a", 2)
  let assert Ok(#(1, 2, updates)) = hive.subscribe(bees, "a")

  let assert Ok(5) = hive.append(bees, "a", 3)
  assert process.receive(updates, 1000) == Ok(Applied(2, 3, 5))

  let assert Ok(run) = hive.wake(bees, "a")
  process.kill(waggle.pid(run))

  let assert Ok(12) = hive.append(bees, "a", 7)
  assert process.receive(updates, 1000) == Ok(Current(2, 5))
  assert process.receive(updates, 1000) == Ok(Applied(3, 7, 12))
}

// A hive subscription carries on after the run stops for idleness and is
// woken again, with no step missed or repeated.
pub fn hive_subscription_survives_an_idle_stop_test() {
  let bees = memory_hive(30)
  let assert Ok(#(0, 0, updates)) = hive.subscribe(bees, "a")
  let assert Ok(2) = hive.append(bees, "a", 2)
  assert process.receive(updates, 1000) == Ok(Applied(1, 2, 2))

  process.sleep(150)
  assert hive.awake(bees) == 0

  // The woken run carries on where the stopped one ended.
  let assert Ok(5) = hive.append(bees, "a", 3)
  assert process.receive(updates, 1000) == Ok(Applied(2, 3, 5))
}

// Subscriptions belong to their id: another id's steps don't arrive.
pub fn hive_subscription_is_per_id_test() {
  let bees = memory_hive(60_000)
  let assert Ok(#(_, _, updates)) = hive.subscribe(bees, "a")
  let assert Ok(_) = hive.append(bees, "b", 9)
  let assert Ok(_) = hive.append(bees, "a", 1)
  assert process.receive(updates, 1000) == Ok(Applied(1, 1, 1))
  assert process.receive(updates, 50) == Error(Nil)
}

// After `unsubscribe`, nothing more arrives.
pub fn hive_unsubscribe_test() {
  let bees = memory_hive(60_000)
  let assert Ok(#(_, _, updates)) = hive.subscribe(bees, "a")
  hive.unsubscribe(bees, "a", updates)
  let assert Ok(_) = hive.append(bees, "a", 1)
  assert process.receive(updates, 50) == Error(Nil)
}

// A subscriber that exits doesn't upset the hive, which drops it.
pub fn hive_survives_a_subscriber_that_exits_test() {
  let bees = memory_hive(60_000)
  let done = process.new_subject()
  let subscriber =
    process.spawn(fn() {
      let assert Ok(_) = hive.subscribe(bees, "a")
      process.send(done, Nil)
    })
  let assert Ok(Nil) = process.receive(done, 1000)
  process.sleep(20)
  assert !process.is_alive(subscriber)
  // Still works for everyone else.
  let assert Ok(1) = hive.append(bees, "a", 1)
}
