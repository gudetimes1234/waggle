//// The 0.3 samples of docs/upgrading.md, compiled and run by `gleam test`;
//// docs_test checks each one is here.

import docs/upgrading_time_travel
import gleam/erlang/process
import gleam/list
import waggle
import waggle/hive

pub type Event {
  Decided(same: Bool)
  Answered(Int)
  ModelFailed(reason: String)
}

pub type Match {
  Match(answers: List(Int), decided: Result(Bool, Nil), decided_at: Int)
}

pub fn apply(state: Match, logged: waggle.Logged(Event)) -> Match {
  case logged.event {
    Decided(same:) -> Match(..state, decided: Ok(same), decided_at: logged.at)
    _ -> state
  }
}

fn sum(total: Int, n: Int) -> Int {
  total + n
}

pub fn upgrading_guide_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(_) = one_error_type(bees)
  let assert Ok(run) = hive.wake(bees, "match-42")
  let assert 5 = snapshot(run)

  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(_) = waggle.append_confirmed(run, 2, 1000)
  let assert Ok(_) = waggle.append_confirmed(run, 3, 1000)
  let #(events, _mine) = opaque_logs(log)
  assert events == [2, 3]
  let assert Ok(other) = waggle.start_log()
  assert upgrading_time_travel.time_travel(log, other) == 5
  assert waggle.read(other) |> result_length == Ok(2)

  following(run)
  hive.stop(bees)
}

fn result_length(r: Result(List(a), e)) -> Result(Int, e) {
  case r {
    Ok(items) -> Ok(list.length(items))
    Error(e) -> Error(e)
  }
}

pub fn one_error_type(bees) {
  // 0.3: the state after the event, once it is in the log
  let assert Ok(total) = hive.append(bees, "match-42", 5)
  case hive.wake(bees, "match-42") {
    Ok(run) -> Ok(run)
    Error(error) -> Error(waggle.describe_error(error))
  }
  |> fn(result) {
    let _ = total
    result
  }
}

pub fn snapshot(run) {
  // 0.3
  let assert Ok(total) = waggle.snapshot(run)
  total
}

pub fn opaque_logs(log) {
  // 0.3
  let assert Ok(logged) = waggle.read(log)
  let events = list.map(logged, fn(logged) { logged.event })
  let mine =
    waggle.new_log(
      read: fn() { Ok(waggle.Contents(events: db_all(), skipped: [])) },
      write: fn(logged) { db_insert(logged) },
    )
  #(events, mine)
}

pub fn work(run) {
  // 0.3
  let work = waggle.background(run, fn() { ask_the_model() })
  waggle.stop(work)
}

pub fn race(run) {
  waggle.race_with(
    run,
    [fn() { ask_the_model() }],
    fn(_) { True },
    waggle.options() |> waggle.timeout(60_000),
  )
}

pub fn following(run) {
  process.spawn(fn() {
    process.sleep(50)
    waggle.append(run, 7)
  })
  // 0.3
  let assert Ok(#(_n, _state, updates)) = waggle.follow(run, 1000)
  let assert Ok(waggle.Applied(logged: waggle.Logged(n:, event:, ..), state:)) =
    process.receive(updates, 1000)
  #(n, event, state)
}

pub fn failures() {
  // 0.3, for background_with
  waggle.options()
  |> waggle.on_failure(fn(failure) {
    case failure {
      waggle.TimedOut | waggle.ReplyTimedOut -> ModelFailed("timed out")
      waggle.Crashed(reason) -> ModelFailed(reason)
    }
  })
}

// ---------------------------------------------------------------- stand-ins

fn ask_the_model() -> Event {
  Answered(42)
}

fn db_all() -> List(waggle.Logged(Event)) {
  []
}

fn db_insert(_logged: waggle.Logged(Event)) -> Result(Nil, waggle.LogError) {
  Ok(Nil)
}
