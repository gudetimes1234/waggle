import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/set
import gleam/string
import waggle.{Applied, Logged}
import waggle/disk
import waggle/hive

fn sum(state: Int, event: Int) -> Int {
  state + event
}

fn upto(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..upto(from + 1, to)]
  }
}

fn dir(name: String) -> String {
  "build/waggle-test/"
  <> name
  <> "-"
  <> int.to_string(int.random(1_000_000_000))
}

// ---------------------------------------------------------------- one run

// A repeated id is dropped: the state, `n` and the log stay as they were,
// followers hear nothing, and the append still answers `Ok`.
pub fn repeated_id_is_dropped_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(#(0, 0, updates)) = waggle.follow(run, 1000)

  assert waggle.append_with_id(run, "x", 5, 1000) == Ok(5)
  assert waggle.append_with_id(run, "x", 5, 1000) == Ok(5)
  assert waggle.append_with_id(run, "x", 100, 1000) == Ok(5)
  assert waggle.append_with_id(run, "y", 1, 1000) == Ok(6)

  assert waggle.n(run) == Ok(2)
  let assert Ok(events) = waggle.read(log)
  assert list.map(events, fn(l) { #(l.id, l.n, l.event) })
    == [#("x", 1, 5), #("y", 2, 1)]
  let assert Ok(Applied(Logged(id: "x", n: 1, ..), 5)) =
    process.receive(updates, 1000)
  let assert Ok(Applied(Logged(id: "y", n: 2, ..), 6)) =
    process.receive(updates, 1000)
  assert process.receive(updates, 50) == Error(Nil)
}

// The ids come back on replay: a new run on the same log drops them too.
pub fn repeated_id_is_dropped_after_a_restart_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(5) = waggle.append_with_id(run, "x", 5, 1000)

  let assert Ok(again) = waggle.start(log, 0, sum)
  assert waggle.append_with_id(again, "x", 5, 1000) == Ok(5)
  assert waggle.n(again) == Ok(1)
}

// A whole new hive on the same files (a restarted program) drops an id the
// old one wrote.
pub fn dedupe_across_a_hive_restart_test() {
  let runs = dir("dedupe")
  let assert Ok(first) =
    hive.new(disk.logs(runs), fn(_) { 0 }, sum) |> hive.start
  let append = fn(bees, event_id, event) {
    hive.append_with(
      bees,
      "a",
      event,
      event_id: event_id,
      retries: 3,
      timeout: 1000,
    )
  }
  let assert Ok(5) = append(first, "x", 5)
  let assert Ok(5) = append(first, "x", 5)
  hive.stop(first)

  let assert Ok(second) =
    hive.new(disk.logs(runs), fn(_) { 0 }, sum) |> hive.start
  assert append(second, "x", 5) == Ok(5)
  assert append(second, "y", 2) == Ok(7)
  let assert Ok(events) = hive.events(second, "a")
  assert list.map(events, fn(l) { #(l.id, l.n) }) == [#("x", 1), #("y", 2)]
}

// Plain appends get new ids each time: the same event twice counts twice.
pub fn plain_appends_are_not_repeats_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(1) = waggle.append_confirmed(run, 1, 1000)
  let assert Ok(2) = waggle.append_confirmed(run, 1, 1000)
  waggle.append(run, 1)
  assert waggle.snapshot(run) == Ok(3)
}

// ---------------------------------------------------------------- storm

// Appenders retry every event many times, and resend some on purpose, while
// a killer kills the run at random moments. Every event ends up in the log
// exactly once, `n` runs 1, 2, 3... with no gap, and the state adds up.
pub fn retry_storm_with_random_kills_test() {
  let assert Ok(logs) = waggle.start_logs()
  storm(hive.new(logs, fn(_) { 0 }, sum), 4, 100, 10)
}

// The same on disk, where a kill can land mid-write.
pub fn retry_storm_on_disk_test() {
  storm(hive.new(disk.logs(dir("storm")), fn(_) { 0 }, sum), 3, 50, 10)
}

fn storm(
  config: hive.Config(String, Int, Int),
  appenders: Int,
  each: Int,
  kills: Int,
) -> Nil {
  // `kills`: at least this many kills must land while the appends go on.
  let assert Ok(bees) = config |> hive.append_timeout(300) |> hive.start
  let assert Ok(0) = hive.get(bees, "a")

  let stop = process.new_subject()
  let killed = process.new_subject()
  process.spawn_unlinked(fn() {
    let control = process.new_subject()
    process.send(stop, control)
    process.send(killed, kill_until_stopped(bees, "a", control, 0))
  })
  let assert Ok(control) = process.receive(stop, 1000)
  let done = process.new_subject()
  list.each(upto(1, appenders), fn(p) {
    process.spawn(fn() {
      list.each(upto(1, each), fn(i) {
        let id = "p" <> int.to_string(p) <> "-" <> int.to_string(i)
        // Paced, so the kills land among the appends.
        process.sleep(int.random(3))
        append_until_confirmed(bees, id, i)
        // A client that didn't hear the answer sends the event again.
        case i % 3 {
          0 -> append_until_confirmed(bees, id, i)
          _ -> Nil
        }
      })
      process.send(done, Nil)
    })
  })
  list.each(upto(1, appenders), fn(_) {
    let assert Ok(Nil) = process.receive(done, 60_000)
  })
  process.send(control, Nil)
  let assert Ok(kills_done) = process.receive(killed, 5000)
  // It did kill runs mid-stream (otherwise this proves nothing).
  assert kills_done >= kills

  let total = appenders * each
  let assert Ok(events) = hive.events(bees, "a")
  let ids = list.map(events, fn(l) { l.id })
  // No duplicates...
  assert list.length(events) == total
  assert set.size(set.from_list(ids)) == total
  // ...no gaps...
  assert list.map(events, fn(l) { l.n }) == upto(1, total)
  // ...and the state is what the events add up to.
  let expected = appenders * { each * { each + 1 } / 2 }
  assert hive.get(bees, "a") == Ok(expected)
  assert waggle.fold(events, 0, sum) == expected
}

// Kill the run every few ms until told to stop; answer with the number of
// kills.
fn kill_until_stopped(
  bees: hive.Hive(String, Int, Int),
  id: String,
  stop: process.Subject(Nil),
  kills: Int,
) -> Int {
  case process.receive(stop, int.random(8)) {
    Ok(Nil) -> kills
    Error(Nil) ->
      case hive.wake(bees, id) {
        Ok(run) -> {
          process.kill(waggle.pid(run))
          kill_until_stopped(bees, id, stop, kills + 1)
        }
        Error(_) -> kill_until_stopped(bees, id, stop, kills)
      }
  }
}

fn append_until_confirmed(
  bees: hive.Hive(String, Int, Int),
  event_id: String,
  event: Int,
) -> Nil {
  case
    hive.append_with(
      bees,
      "a",
      event,
      event_id: event_id,
      retries: 50,
      timeout: 300,
    )
  {
    Ok(_) -> Nil
    Error(error) ->
      panic as { "never confirmed: " <> event_id <> string.inspect(error) }
  }
}

// ---------------------------------------------------------------- ids

// New ids are unique, and later ones sort after earlier ones.
pub fn new_ids_are_unique_and_sorted_test() {
  let ids = list.map(upto(1, 2000), fn(_) { waggle.new_id() })
  assert set.size(set.from_list(ids)) == 2000
  assert list.sort(ids, string.compare) == ids
  list.each(ids, fn(id) {
    assert string.length(id) == 26
  })
}

// ---------------------------------------------------------------- folds

fn logged(id: String, n: Int, event: Int) -> waggle.Logged(Int) {
  waggle.Logged(id:, at: n * 1000, n:, event:)
}

// `steps` and `fold` skip a repeated id the way a run does; an empty id is
// never a repeat.
pub fn steps_and_fold_skip_repeats_test() {
  let events = [
    logged("a", 1, 2),
    logged("a", 2, 2),
    logged("", 3, 3),
    logged("", 4, 3),
    logged("b", 5, 7),
  ]
  assert waggle.fold(events, 0, sum) == 15
  assert list.map(waggle.steps(events, 0, sum), fn(s) { #({ s.0 }.n, s.1) })
    == [#(1, 2), #(3, 5), #(4, 8), #(5, 15)]
}

// The `_logged` versions give `apply` the envelope.
pub fn logged_apply_sees_the_envelope_test() {
  let last_at = fn(_state: Int, logged: waggle.Logged(Int)) { logged.at }
  let events = [logged("a", 1, 2), logged("b", 2, 2)]
  assert waggle.fold_logged(events, 0, last_at) == 2000
  assert list.map(waggle.steps_logged(events, 0, last_at), fn(s) { s.1 })
    == [1000, 2000]

  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start_logged(log, 0, last_at)
  let before = now_ms()
  let assert Ok(at) = waggle.append_confirmed(run, 1, 1000)
  assert at >= before

  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new_logged(logs, fn(_) { 0 }, fn(_, l: waggle.Logged(Int)) { l.n })
    |> hive.start
  let assert Ok(1) = hive.append(bees, "a", 9)
  let assert Ok(2) = hive.append(bees, "a", 9)
}

@external(erlang, "waggle_ffi", "now_ms")
fn now_ms() -> Int

// `hive.append_with_id` takes your own event id with the hive's retries and
// timeout: the same id twice counts once, across a restart of the hive.
pub fn hive_append_with_id_counts_once_test() {
  let logs = disk.logs(dir("append-with-id"))
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(5) = hive.append_with_id(bees, "a", 5, event_id: "req-1")
  let assert Ok(5) = hive.append_with_id(bees, "a", 5, event_id: "req-1")
  hive.stop(bees)
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(5) = hive.append_with_id(bees, "a", 5, event_id: "req-1")
  let assert Ok(7) = hive.append_with_id(bees, "a", 2, event_id: "req-2")
  hive.stop(bees)
}
