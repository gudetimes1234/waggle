//// The samples of docs/coming-from-langgraph.md, compiled by `gleam test`;
//// docs_test checks each one is here.

import gleam/dict
import gleam/erlang/process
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

pub fn threads(logs) {
  let assert Ok(matches) = hive.new(logs, init, apply) |> hive.start
  let assert Ok(_state) =
    hive.append(
      matches,
      "r_2",
      Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"),
    )
  matches
}

pub fn checkpointers() {
  // One file per id under ./runs, synced on every write.
  hive.new(disk.logs("runs"), init, apply)
}

pub fn time_travel(log, matches) {
  // The state after event 2, and the state before any event and after each.
  let assert Ok(after_two) = waggle.state_at(log, init("r_2"), apply, 2)
  let assert Ok(states) = waggle.history(log, init("r_2"), apply)

  // Each event with the state after it, from any list of events.
  let assert Ok(events) = hive.events(matches, "r_2")
  let steps = waggle.steps(events, init("r_2"), apply)

  // Copy the first 2 events into a new log, and carry on from there.
  let assert Ok(other) = waggle.start_log()
  let assert Ok(Nil) = waggle.fork(log, 2, other)
  let assert Ok(retry) = waggle.start(other, init("r_2"), apply)
  #(after_two, states, steps, retry)
}

pub fn streaming(matches) {
  // The state after event n, then Applied(logged:, state:) for each event
  // after it, in order; logged.n is its place in the log.
  let assert Ok(#(n, state, updates)) = hive.subscribe(matches, "r_2")
  let next = process.receive(updates, 5000)
  #(n, state, next)
}

pub fn views_across_threads(matches) {
  let assert Ok(totals) =
    hive.project(
      matches,
      ids: fn() { disk.ids("runs") },
      init: dict.new(),
      handle: fn(totals, id, _logged, state) { dict.insert(totals, id, state) },
    )
  totals
}

pub fn send(run, a, b) {
  waggle.gather(
    run,
    [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }],
    ModelFailed,
    AllAnswered,
  )
}

pub fn interrupts(run) {
  waggle.append(run, PersonDecided(False))
}

pub type Turn {
  Turn(String)
}

pub fn conversations(run) {
  let chat = waggle.start_worker(run, chat_loop, waggle.options())
  waggle.send(chat, Turn("How do I start?"))
}

// ---------------------------------------------------------------- stand-ins

fn ask_small(_a: String, _b: String) -> Event {
  ModelSaid(model: "small", same: True, p: 0.9)
}

fn ask_big(_a: String, _b: String) -> Event {
  ModelSaid(model: "big", same: True, p: 0.99)
}

fn chat_loop(turns, emit) -> Event {
  case process.receive_forever(turns) {
    Turn(text) -> {
      let assert Ok(_) = emit(Asked(text, ""))
      chat_loop(turns, emit)
    }
  }
}
