//// The samples of docs/getting-started.md, compiled by `gleam test`;
//// docs_test checks each one is here. The `_test` functions also run them,
//// with stand-ins for the model calls.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import waggle
import waggle/disk
import waggle/hive

pub type Event {
  Asked(a: String, b: String)
  ModelSaid(model: String, same: Bool, p: Float)
  ModelFailed(reason: String)
  AllAnswered
  PersonDecided(same: Bool)
}

pub type Match {
  Match(
    a: String,
    b: String,
    answers: List(#(String, Bool, Float)),
    failures: Int,
    decided: Result(Bool, Nil),
  )
}

pub fn init(_id: String) -> Match {
  Match(a: "", b: "", answers: [], failures: 0, decided: Error(Nil))
}

pub fn apply(state: Match, event: Event) -> Match {
  case event {
    Asked(a:, b:) -> Match(..state, a:, b:)
    ModelSaid(model:, same:, p:) ->
      Match(..state, answers: [#(model, same, p), ..state.answers])
    ModelFailed(_) -> Match(..state, failures: state.failures + 1)
    AllAnswered -> state
    PersonDecided(same:) -> Match(..state, decided: Ok(same))
  }
}

// ---------------------------------------------------------------- a first run

pub fn a_first_run_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, init("r_2"), apply)

  let assert Ok(state) =
    waggle.append_confirmed(
      run,
      Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"),
      5000,
    )
  assert state.a == "NORTHBRIDGE SYS"

  let _ = calling_a_model(run)
  let assert Ok(Match(answers: [#("small", True, 0.9)], ..)) =
    waggle.snapshot(run)

  two_models_at_once(run)
  a_person_in_the_loop(run)
  timeouts_and_cleanup(run)
}

pub fn calling_a_model(run: waggle.Run(Match, Event)) {
  let work =
    waggle.background(run, fn() {
      ask_small("NORTHBRIDGE SYS", "North Bridge Systems Inc")
    })

  // Wait until it is over: its answer is in the state by then.
  let assert Ok(Nil) = waggle.await(work, 5000)
}

pub fn two_models_at_once(run: waggle.Run(Match, Event)) {
  let a = "NORTHBRIDGE SYS"
  let b = "North Bridge Systems Inc"

  waggle.race(
    run,
    [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }],
    fn(event) {
      case event {
        ModelSaid(p:, ..) -> p >=. 0.8
        _ -> False
      }
    },
  )

  waggle.gather(
    run,
    [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }],
    ModelFailed,
    AllAnswered,
  )
}

pub fn a_person_in_the_loop(run: waggle.Run(Match, Event)) {
  waggle.append(run, PersonDecided(False))
}

// ---------------------------------------------------------------- many runs

pub fn many_runs_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(matches) = hive.new(logs, init, apply) |> hive.start

  let assert Ok(_) =
    hive.append(
      matches,
      "r_2",
      Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"),
    )
  let assert Ok(before) = hive.append(matches, "r_2", PersonDecided(False))
  let assert Ok(run) = hive.wake(matches, "r_2")

  process.kill(waggle.pid(run))

  // The supervisor has started r_2 again, and it replayed its log.
  assert hive.get(matches, "r_2") == Ok(before)

  let assert Ok(_) = own_ids(matches, Request(id: "req-1"))
  // The same request again: dropped as a repeat.
  let assert Ok(_) = own_ids(matches, Request(id: "req-1"))
  let assert Ok(Match(decided: Ok(False), ..)) = hive.get(matches, "r_2")
  watching_a_run(matches)
  hive.stop(matches)
}

pub type Request {
  Request(id: String)
}

pub fn own_ids(matches, request: Request) {
  hive.append_with(
    matches,
    "r_2",
    PersonDecided(False),
    event_id: request.id,
    retries: 10,
    timeout: 2000,
  )
}

pub fn watching_a_run(matches) {
  let assert Ok(#(_n, state, updates)) = hive.subscribe(matches, "r_2")
  show(state)
  case process.receive(updates, 5000) {
    // One new event, and the state after it.
    Ok(waggle.Applied(state:, ..)) -> show(state)
    // After a crash: the new run's state. Steps the old run applied but never
    // sent are folded in.
    Ok(waggle.Current(state:, ..)) -> show(state)
    Error(Nil) -> Nil
  }
}

// ---------------------------------------------------------------- cleanup

pub fn timeouts_and_cleanup(run: waggle.Run(Match, Event)) {
  let a = "NORTHBRIDGE SYS"
  let b = "North Bridge Systems Inc"
  waggle.background_with(
    run,
    fn() {
      let child = start_the_cli(a, b)
      // Known only once the work runs: cleaned up if it is cancelled,
      // times out or crashes.
      waggle.defer_cleanup(fn() { kill_os_process(child) })
      read_answer(child)
    },
    waggle.options()
      |> waggle.timeout(15_000)
      |> waggle.on_cancel(fn() { remove_temp_folder() })
      |> waggle.on_failure(fn(failure) {
        case failure {
          waggle.TimedOut | waggle.ReplyTimedOut -> ModelFailed("timed out")
          waggle.Crashed(reason) -> ModelFailed(reason)
        }
      }),
  )
}

// ---------------------------------------------------------------- files

pub fn keeping_events_in_files() {
  let assert Ok(matches) =
    hive.new(disk.logs("runs"), init, apply) |> hive.start
  hive.stop(matches)
}

pub fn keeping_events_as_json() {
  let codec = disk.json(event_to_json, event_decoder())
  let assert Ok(matches) =
    hive.new(disk.logs_with("runs", codec), init, apply) |> hive.start
  hive.stop(matches)
}

// ---------------------------------------------------------------- stand-ins

fn ask_small(_a: String, _b: String) -> Event {
  ModelSaid(model: "small", same: True, p: 0.9)
}

fn ask_big(_a: String, _b: String) -> Event {
  ModelSaid(model: "big", same: True, p: 0.99)
}

fn show(state: Match) -> Nil {
  process.send(process.new_subject(), state)
}

fn start_the_cli(_a: String, _b: String) -> Int {
  0
}

fn kill_os_process(_os_pid: Int) -> Nil {
  Nil
}

fn read_answer(_os_pid: Int) -> Event {
  ModelSaid(model: "cli", same: False, p: 0.6)
}

fn remove_temp_folder() -> Nil {
  Nil
}

fn event_to_json(event: Event) -> json.Json {
  case event {
    PersonDecided(same:) ->
      json.object([
        #("type", json.string("decided")),
        #("same", json.bool(same)),
      ])
    _ -> json.object([#("type", json.string("other"))])
  }
}

fn event_decoder() -> decode.Decoder(Event) {
  use same <- decode.field("same", decode.bool)
  decode.success(PersonDecided(same:))
}
