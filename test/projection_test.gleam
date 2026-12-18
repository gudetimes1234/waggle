import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import waggle.{type Logged}
import waggle/disk
import waggle/hive
import waggle/testing

fn sum(state: Int, event: Int) -> Int {
  state + event
}

/// What a projection that keeps everything saw: per id, newest first, each
/// event's `n`, the event and the state after it.
type Seen =
  dict.Dict(String, List(#(Int, Int, Int)))

fn record(seen: Seen, id: String, logged: Logged(Int), state: Int) -> Seen {
  dict.upsert(seen, id, fn(old) {
    case old {
      Some(old) -> [#(logged.n, logged.event, state), ..old]
      None -> [#(logged.n, logged.event, state)]
    }
  })
}

/// What the projection should have seen for `id`: every step of its log.
fn expected(bees, id: String) -> List(#(Int, Int, Int)) {
  let assert Ok(events) = hive.events(bees, id)
  waggle.steps(events, 0, sum)
  |> list.map(fn(step) { #({ step.0 }.n, { step.0 }.event, step.1) })
}

fn seen_of(seen: Seen, id: String) -> List(#(Int, Int, Int)) {
  dict.get(seen, id)
  |> fn(found) {
    case found {
      Ok(steps) -> list.reverse(steps)
      Error(Nil) -> []
    }
  }
}

fn disk_hive(dir: String, idle_ms: Int) {
  let assert Ok(bees) =
    hive.new(disk.logs(dir), fn(_) { 0 }, sum)
    |> hive.idle_after(idle_ms)
    |> hive.start
  bees
}

// Events written before the projection starts are each seen once, from
// asleep and awake ids alike, and so are the ones after it, new ids too.
pub fn projection_started_after_events_sees_them_all_once_test() {
  let dir = testing.temp_dir("projection-late")
  let bees = disk_hive(dir, 60_000)
  list.each(["a", "b", "c"], fn(id) {
    list.each([1, 2, 3], fn(n) {
      let assert Ok(_) = hive.append(bees, id, n)
    })
  })
  // "a" and "b" stay awake; "c" is a log with no run.
  hive.stop(bees)
  let bees = disk_hive(dir, 60_000)
  let assert Ok(_) = hive.wake(bees, "a")
  let assert Ok(_) = hive.append(bees, "b", 4)

  let assert Ok(seen) =
    hive.project(
      bees,
      ids: fn() { disk.ids(dir) },
      init: dict.new(),
      handle: record,
    )
  let assert Ok(_) = hive.append(bees, "a", 5)
  let assert Ok(_) = hive.append(bees, "d", 6)
  let assert Ok(all) = hive.caught_up(seen, 5000)

  list.each(["a", "b", "c", "d"], fn(id) {
    assert seen_of(all, id) == expected(bees, id)
  })
  assert seen_of(all, "a") == [#(1, 1, 1), #(2, 2, 3), #(3, 3, 6), #(4, 5, 11)]
  assert seen_of(all, "d") == [#(1, 6, 6)]
  hive.stop(bees)
}

// An id the listing leaves out is read whole when its run first wakes.
pub fn unlisted_id_is_read_when_it_wakes_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum) |> hive.idle_after(30) |> hive.start
  let assert Ok(_) = hive.append(bees, "x", 2)
  let assert Ok(_) = hive.append(bees, "x", 3)
  assert testing.eventually(within: 2000, check: fn() { hive.awake(bees) == 0 })

  let assert Ok(seen) =
    hive.project(bees, ids: fn() { Ok([]) }, init: dict.new(), handle: record)
  let assert Ok(none) = hive.caught_up(seen, 1000)
  assert none == dict.new()

  let assert Ok(5) = hive.get(bees, "x")
  let assert Ok(all) = hive.caught_up(seen, 1000)
  assert seen_of(all, "x") == [#(1, 2, 2), #(2, 3, 5)]
}

// Several ids appended to at once while runs are killed at random and stop
// for idleness: the projection sees every event of every id exactly once,
// in order, with the right state.
pub fn no_gap_or_repeat_across_kills_test() {
  let dir = testing.temp_dir("projection-chaos")
  let bees = disk_hive(dir, 20)
  let ids = ["a", "b", "c", "d"]
  let assert Ok(seen) =
    hive.project(
      bees,
      ids: fn() { disk.ids(dir) },
      init: dict.new(),
      handle: record,
    )
  // Appenders keep going until the killer has killed 40 times.
  let stops = process.new_subject()
  let done = process.new_subject()
  list.each(ids, fn(id) {
    process.spawn(fn() {
      let stop = process.new_subject()
      process.send(stops, stop)
      let sent = append_until(bees, id, stop, 1)
      process.send(done, #(id, sent))
    })
  })
  let stops =
    list.map(ids, fn(_) {
      let assert Ok(stop) = process.receive(stops, 1000)
      stop
    })
  let killed = process.new_subject()
  process.spawn(fn() { process.send(killed, kill_runs(bees, ids, 40)) })
  let assert Ok(Nil) = process.receive(killed, 30_000)
  list.each(stops, process.send(_, Nil))
  let sent =
    list.map(ids, fn(_) {
      let assert Ok(pair) = process.receive(done, 60_000)
      pair
    })
    |> dict.from_list

  let assert Ok(all) = hive.caught_up(seen, 10_000)
  list.each(ids, fn(id) {
    let got = seen_of(all, id)
    let assert Ok(last) = dict.get(sent, id)
    assert list.map(got, fn(step) { step.1 }) == one_to(last)
    assert got == expected(bees, id)
  })

  // A second projection, started now, reads the same from the logs.
  let assert Ok(late) =
    hive.project(
      bees,
      ids: fn() { disk.ids(dir) },
      init: dict.new(),
      handle: record,
    )
  let assert Ok(again) = hive.caught_up(late, 10_000)
  assert again == all
  hive.stop(bees)
}

// A projection stops with its hive, and says so.
pub fn projection_stops_with_the_hive_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(count) =
    hive.project(
      bees,
      ids: fn() { Ok([]) },
      init: 0,
      handle: fn(count, _, _, _) { count + 1 },
    )
  let assert Ok(_) = hive.append(bees, "a", 1)
  assert hive.caught_up(count, 1000) == Ok(1)
  hive.stop(bees)
  assert hive.caught_up(count, 1000) == Error(waggle.HiveStopped)
}

// A stopped projection gets nothing more, and the hive carries on.
pub fn stop_projection_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(count) =
    hive.project(
      bees,
      ids: fn() { Ok([]) },
      init: 0,
      handle: fn(count, _, _, _) { count + 1 },
    )
  let assert Ok(_) = hive.append(bees, "a", 1)
  assert hive.caught_up(count, 1000) == Ok(1)
  hive.stop_projection(count)
  assert hive.append(bees, "a", 1) == Ok(2)
  let assert Error(waggle.RunDown(_)) = hive.caught_up(count, 1000)
}

fn one_to(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}

// Append 1, 2, 3, ... to `id` until told to stop; returns the last one.
fn append_until(bees, id: String, stop, n: Int) -> Int {
  let assert Ok(_) =
    hive.append_with(
      bees,
      id,
      n,
      event_id: id <> "-" <> int.to_string(n),
      retries: 50,
      timeout: 2000,
    )
  // Now and then long enough for the run to stop for idleness.
  case n % 20 {
    0 -> process.sleep(40)
    _ -> Nil
  }
  case process.receive(stop, 0) {
    Ok(Nil) -> n
    Error(Nil) -> append_until(bees, id, stop, n + 1)
  }
}

// Kill a random id's run, `left` times, at random intervals.
fn kill_runs(bees, ids: List(String), left: Int) -> Nil {
  case left {
    0 -> Nil
    _ -> {
      process.sleep(5 + int.random(15))
      let assert Ok(id) = list.first(list.sample(ids, 1))
      case hive.wake(bees, id) {
        Ok(run) -> {
          process.kill(waggle.pid(run))
          kill_runs(bees, ids, left - 1)
        }
        Error(_) -> kill_runs(bees, ids, left)
      }
    }
  }
}

// `project_with`: the events in the listed logs on start go to `replay`,
// then `replayed` runs once, then every later event goes to `handle`, an
// id the listing left out included.
pub fn project_with_tells_the_start_apart_test() {
  let dir = testing.temp_dir("project-with")
  let bees = disk_hive(dir, 60_000)
  let assert Ok(_) = hive.append(bees, "a", 1)
  let assert Ok(_) = hive.append(bees, "a", 2)
  let assert Ok(_) = hive.append(bees, "b", 3)
  let assert Ok(projection) =
    hive.project_with(
      bees,
      ids: fn() { Ok(["a"]) },
      init: [],
      replay: fn(seen, id, logged: Logged(Int), _state) {
        [#("replay", id, logged.event), ..seen]
      },
      replayed: fn(seen) { [#("replayed", "", 0), ..seen] },
      handle: fn(seen, id, logged: Logged(Int), _state) {
        [#("handle", id, logged.event), ..seen]
      },
    )
  let assert Ok(_) = hive.append(bees, "a", 4)
  let assert Ok(seen) = hive.caught_up(projection, 2000)
  let seen = list.reverse(seen)
  assert list.take(seen, 3)
    == [#("replay", "a", 1), #("replay", "a", 2), #("replayed", "", 0)]
  // "b" was left out of the listing: its run, awake, is read whole later.
  assert list.sort(list.drop(seen, 3), fn(x, y) { int.compare(x.2, y.2) })
    == [#("handle", "b", 3), #("handle", "a", 4)]
  hive.stop(bees)
}
