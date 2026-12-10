//// Agent runs as BEAM processes.
////
//// A run is a process that holds some state. The state changes only through
//// events, which a pure function folds in one at a time:
//// `apply(state, event) -> state`. Every event also goes to the run's log, so
//// a run that dies can be started again and replay the log back to the same
//// state.
////
//// Slow work, such as a model call, runs in its own process with
//// `background`, `race` or `gather`, and its answer comes back as an event.
//// The run keeps answering `snapshot` meanwhile, and replaying never calls the
//// model again, because its answer is already in the log.
////
//// ## Quick start
////
//// ```gleam
//// import waggle
////
//// // The state is a total, and each event adds to it. `apply` must be pure:
//// // no clock, no randomness, no I/O.
//// fn apply(total: Int, event: Int) -> Int {
////   total + event
//// }
////
//// pub fn main() {
////   let assert Ok(log) = waggle.start_log()
////   let assert Ok(run) = waggle.start(log, 0, apply)
////
////   waggle.append(run, 2)
////   waggle.background(run, fn() { 3 })  // runs in its own process
////
////   waggle.snapshot(run)  // 2 now, 5 once the background work lands
//// }
//// ```
////
//// - `waggle/hive` keeps one run per id under a supervisor, starts each run
////   on demand and stops it when idle.
//// - `waggle/disk` keeps logs in files.
//// - The guides cover the rest: getting started, rules for `apply`, and how
////   waggle lines up with LangGraph.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

// ---------------------------------------------------------------- logs

/// Where a run's events are kept. `read` returns every event, oldest first.
/// `write` adds one at the end.
///
/// Any pair of functions works, so a log can live anywhere: in memory
/// (`start_log`), in a file (`waggle/disk`), or in a database or a stream you
/// write yourself. A run is the only writer to its log.
pub type Log(event) {
  Log(read: fn() -> List(event), write: fn(event) -> Nil)
}

type LogMsg(key, event) {
  LogWrite(key, event)
  LogRead(key, reply: Subject(List(event)))
}

/// A log kept in memory, by a process of its own, so it outlives any run
/// that crashes. Gone when the program stops: use `waggle/disk` to keep it.
///
/// The log's process is linked to the caller.
///
/// ```gleam
/// let assert Ok(log) = waggle.start_log()
/// let assert Ok(run) = waggle.start(log, 0, apply)
/// ```
pub fn start_log() -> Result(Log(event), actor.StartError) {
  use logs <- result.map(start_logs())
  logs(Nil)
}

/// Many in-memory logs, one per key, kept by one process. Give it to
/// `waggle/hive` so each id gets its own log.
///
/// ```gleam
/// let assert Ok(logs) = waggle.start_logs()
/// let assert Ok(bees) = hive.new(logs, fn(_id) { 0 }, apply) |> hive.start
/// ```
pub fn start_logs() -> Result(fn(key) -> Log(event), actor.StartError) {
  use started <- result.map(
    actor.new(dict.new())
    |> actor.on_message(logs_loop)
    |> actor.start,
  )
  let store = started.data
  fn(key) {
    Log(
      read: fn() { process.call(store, 5000, LogRead(key, _)) },
      write: fn(event) { process.send(store, LogWrite(key, event)) },
    )
  }
}

fn logs_loop(
  logs: Dict(key, List(event)),
  msg: LogMsg(key, event),
) -> actor.Next(Dict(key, List(event)), LogMsg(key, event)) {
  case msg {
    LogWrite(key, event) ->
      actor.continue(
        dict.upsert(logs, key, fn(events) {
          [event, ..option.unwrap(events, [])]
        }),
      )
    LogRead(key, reply) -> {
      let events = dict.get(logs, key) |> result.unwrap([])
      process.send(reply, list.reverse(events))
      actor.continue(logs)
    }
  }
}

// ---------------------------------------------------------------- time travel

/// The state after the first `n` events, without starting a run. The same
/// idea as LangGraph's state history, worked out from the events.
///
/// ```gleam
/// // The log holds 2, 3 and 7.
/// waggle.state_at(log, 0, apply, 2)
/// // -> 5
/// ```
pub fn state_at(
  log: Log(event),
  init: state,
  apply: fn(state, event) -> state,
  n: Int,
) -> state {
  log.read() |> list.take(n) |> list.fold(init, apply)
}

/// The state before any event, then after each one: item `n` is
/// `state_at(log, init, apply, n)`.
///
/// ```gleam
/// // The log holds 2, 3 and 7.
/// waggle.history(log, 0, apply)
/// // -> [0, 2, 5, 12]
/// ```
pub fn history(
  log: Log(event),
  init: state,
  apply: fn(state, event) -> state,
) -> List(state) {
  [init, ..list.scan(log.read(), init, apply)]
}

/// Copy the first `n` events of `from` into `to`. A run started on `to` picks
/// up from step `n`, and whatever it does next leaves `from` alone. Use it to
/// try a different answer at a past step.
///
/// ```gleam
/// let assert Ok(other) = waggle.start_log()
/// waggle.fork(log, 2, other)
/// let assert Ok(retry) = waggle.start(other, 0, apply)
/// ```
pub fn fork(from: Log(event), n: Int, to: Log(event)) -> Nil {
  from.read() |> list.take(n) |> list.each(to.write)
}

// ---------------------------------------------------------------- the run

/// A handle to a running run. Pass it to `append`, `snapshot` and the rest.
pub opaque type Run(state, event) {
  Run(subject: Subject(RunMsg(state, event)), pid: Pid)
}

/// The run's process id: to monitor it, link to it, or kill it in a test.
pub fn pid(run: Run(state, event)) -> Pid {
  run.pid
}

/// Ask the run for its state, replying to `reply`. `waggle/hive` uses this to
/// wait on either the answer or the run going down.
@internal
pub fn ask_snapshot(run: Run(state, event), reply: Subject(state)) -> Nil {
  process.send(run.subject, Snapshot(reply))
}

/// One step, as a subscriber sees it: the event and the state after it.
/// See `subscribe`.
pub type Step(state, event) {
  Step(event: event, state: state)
}

/// Messages the run process understands.
@internal
pub type RunMsg(state, event) {
  Append(event)
  Snapshot(reply: Subject(state))
  Subscribe(Subject(Step(state, event)))
  Track(Pid)
  CancelAll
  Idle(seen: Int)
}

type RunState(state, event) {
  RunState(
    self: Subject(RunMsg(state, event)),
    log: Log(event),
    state: state,
    apply: fn(state, event) -> state,
    workers: List(Pid),
    subscribers: List(Subject(Step(state, event))),
    idle_ms: Option(Int),
    seen: Int,
  )
}

/// Start a run, linked to the caller. It replays the whole log through
/// `apply` before it takes new events, so starting a run again after a crash
/// restores its state.
///
/// The replay happens inside the new process and has 10 seconds to finish.
/// To have runs restarted for you, use `waggle/hive`.
///
/// The run is linked to the caller: if one crashes, so does the other. Start
/// runs inside your own supervisor, or use `waggle/hive`, which does that.
///
/// ```gleam
/// let assert Ok(run) = waggle.start(log, 0, apply)
/// waggle.append(run, 2)
///
/// // Another run on the same log comes back to the same state.
/// let assert Ok(again) = waggle.start(log, 0, apply)
/// waggle.snapshot(again)
/// // -> 2
/// ```
pub fn start(
  log: Log(event),
  init: state,
  apply: fn(state, event) -> state,
) -> Result(Run(state, event), actor.StartError) {
  start_run(log, init, apply, None, fn(_) { Nil })
  |> result.map(fn(started) { started.data })
}

/// Start a run the way `waggle/hive` does: it stops by itself after `idle_ms`
/// with no messages and no work in flight, and `on_start` sees it before it
/// takes any message.
@internal
pub fn start_run(
  log: Log(event),
  init: state,
  apply: fn(state, event) -> state,
  idle_ms: Option(Int),
  on_start: fn(Run(state, event)) -> Nil,
) -> actor.StartResult(Run(state, event)) {
  actor.new_with_initialiser(10_000, fn(self) {
    // The replay runs inside the new process, so a supervisor restarting it
    // is never blocked by a long log.
    let state = list.fold(log.read(), init, apply)
    let run = Run(self, process.self())
    on_start(run)
    let st = RunState(self, log, state, apply, [], [], idle_ms, 0)
    schedule_idle(st)
    actor.initialised(st) |> actor.returning(run) |> Ok
  })
  |> actor.on_message(run_loop)
  |> actor.start
}

fn schedule_idle(st: RunState(state, event)) -> Nil {
  case st.idle_ms {
    Some(ms) -> {
      process.send_after(st.self, ms, Idle(st.seen))
      Nil
    }
    None -> Nil
  }
}

fn run_loop(
  st: RunState(state, event),
  msg: RunMsg(state, event),
) -> actor.Next(RunState(state, event), RunMsg(state, event)) {
  case msg {
    Idle(seen) ->
      case seen == st.seen, list.any(st.workers, process.is_alive) {
        // Nothing has come in since this timer was set, and no work is in
        // flight: stop normally, so the supervisor leaves it stopped.
        True, False -> actor.stop()
        True, True -> {
          schedule_idle(st)
          actor.continue(st)
        }
        False, _ -> actor.continue(st)
      }
    _ -> {
      let st = handle(RunState(..st, seen: st.seen + 1), msg)
      schedule_idle(st)
      actor.continue(st)
    }
  }
}

fn handle(
  st: RunState(state, event),
  msg: RunMsg(state, event),
) -> RunState(state, event) {
  case msg {
    Append(event) -> {
      st.log.write(event)
      let state = st.apply(st.state, event)
      list.each(st.subscribers, process.send(_, Step(event, state)))
      RunState(..st, state:)
    }
    Snapshot(reply) -> {
      process.send(reply, st.state)
      st
    }
    Subscribe(subscriber) ->
      RunState(..st, subscribers: [subscriber, ..st.subscribers])
    Track(pid) ->
      RunState(..st, workers: [pid, ..list.filter(st.workers, process.is_alive)])
    CancelAll -> {
      list.each(st.workers, process.kill)
      RunState(..st, workers: [])
    }
    Idle(_) -> st
  }
}

/// Add an event. The run writes it to the log, then folds it into state.
/// Returns straight away; a `snapshot` after it sees the event, because
/// messages from one process arrive in order.
///
/// ```gleam
/// waggle.append(run, 2)
/// waggle.snapshot(run)
/// // -> 2
/// ```
pub fn append(run: Run(state, event), event: event) -> Nil {
  process.send(run.subject, Append(event))
}

/// Read the current state. The run keeps answering while work is in flight.
/// Panics if the run doesn't answer within 1 second.
pub fn snapshot(run: Run(state, event)) -> state {
  process.call(run.subject, 1000, Snapshot)
}

/// Get every step from now on: the event and the state after it, in order.
/// Call it from the process that will receive them. This is waggle's version
/// of LangGraph's streaming. Steps before the call aren't sent, and a run that
/// restarts forgets its subscribers.
///
/// ```gleam
/// let steps = waggle.subscribe(run)
/// waggle.append(run, 2)
/// process.receive(steps, 1000)
/// // -> Ok(Step(event: 2, state: 2))
/// ```
pub fn subscribe(run: Run(state, event)) -> Subject(Step(state, event)) {
  let steps = process.new_subject()
  process.send(run.subject, Subscribe(steps))
  steps
}

/// Kill every background process this run started and has not finished:
/// `background` work, `race` candidates and `gather` branches. Their results
/// are never appended.
pub fn cancel(run: Run(state, event)) -> Nil {
  process.send(run.subject, CancelAll)
}

/// Run slow work in its own process. The run keeps answering snapshots
/// meanwhile. When the work finishes, its result is appended. If the work
/// crashes, only its own process dies and nothing is appended.
///
/// Put a model call here, never in `apply`: its answer becomes an event, so
/// a replay reads the answer from the log instead of asking again.
///
/// ```gleam
/// waggle.background(run, fn() {
///   let answer = ask_the_model(question)
///   ModelAnswered(id: question.id, answer:)
/// })
/// ```
pub fn background(run: Run(state, event), work: fn() -> event) -> Pid {
  let pid = process.spawn_unlinked(fn() { append(run, work()) })
  process.send(run.subject, Track(pid))
  pid
}

/// Start every candidate at once. The first result that `accept` allows is
/// appended, and the remaining candidates are killed. If none is accepted,
/// nothing is appended, so record that yourself if it matters.
///
/// Each candidate has 60 seconds to answer.
///
/// ```gleam
/// // Ask a small model and a big one; keep whichever is sure first.
/// waggle.race(
///   run,
///   [fn() { ask_small(question) }, fn() { ask_big(question) }],
///   fn(answer) { answer.p >=. 0.8 },
/// )
/// ```
pub fn race(
  run: Run(state, event),
  candidates: List(fn() -> event),
  accept: fn(event) -> Bool,
) -> Pid {
  process.spawn_unlinked(fn() {
    let results = process.new_subject()
    let pids =
      list.map(candidates, fn(work) {
        let pid = process.spawn_unlinked(fn() { process.send(results, work()) })
        process.send(run.subject, Track(pid))
        pid
      })
    wait_for_winner(run, results, pids, list.length(candidates), accept)
  })
}

fn wait_for_winner(
  run: Run(state, event),
  results: Subject(event),
  pids: List(Pid),
  remaining: Int,
  accept: fn(event) -> Bool,
) -> Nil {
  case remaining {
    0 -> Nil
    _ ->
      case process.receive(results, 60_000) {
        Error(Nil) -> Nil
        Ok(event) ->
          case accept(event) {
            True -> {
              list.each(pids, process.kill)
              append(run, event)
            }
            False -> wait_for_winner(run, results, pids, remaining - 1, accept)
          }
      }
  }
}

/// Start every branch at once and append each result as it lands. A branch
/// that crashes appends `failed(reason)` instead, so one bad branch never
/// leaves the run waiting. When every branch is in, `done` is appended.
/// Branches killed by `cancel` append nothing, and neither does `done`.
///
/// This is the map-reduce shape LangGraph builds with `Send`: `apply` sees
/// each result, then `done`, and can combine them there.
///
/// ```gleam
/// waggle.gather(
///   run,
///   list.map(documents, fn(doc) { fn() { Summarised(summarise(doc)) } }),
///   fn(reason) { SummaryFailed(reason) },
///   AllSummarised,
/// )
/// ```
pub fn gather(
  run: Run(state, event),
  branches: List(fn() -> event),
  failed: fn(String) -> event,
  done: event,
) -> Pid {
  let coordinator =
    process.spawn_unlinked(fn() {
      // Branches hand their results to this process, which appends them, so
      // every result reaches the run before `done` does.
      let results = process.new_subject()
      let pids =
        list.map(branches, fn(work) {
          let pid =
            process.spawn_unlinked(fn() {
              process.send(results, #(process.self(), work()))
            })
          process.send(run.subject, Track(pid))
          process.monitor(pid)
          pid
        })
      let selector =
        process.new_selector()
        |> process.select_map(results, Landed)
        |> process.select_monitors(Fell)
      case wait_for_all(run, selector, pids, failed) {
        True -> append(run, done)
        False -> Nil
      }
    })
  process.send(run.subject, Track(coordinator))
  coordinator
}

type Branch(event) {
  Landed(#(Pid, event))
  Fell(process.Down)
}

// Returns False when a branch was cancelled.
fn wait_for_all(
  run: Run(state, event),
  selector: process.Selector(Branch(event)),
  waiting: List(Pid),
  failed: fn(String) -> event,
) -> Bool {
  case waiting {
    [] -> True
    _ ->
      case process.selector_receive_forever(selector) {
        Landed(#(pid, event)) -> {
          append(run, event)
          wait_for_all(
            run,
            selector,
            list.filter(waiting, fn(p) { p != pid }),
            failed,
          )
        }
        Fell(process.ProcessDown(reason: process.Killed, ..)) -> False
        Fell(process.ProcessDown(pid:, reason: process.Abnormal(why), ..)) ->
          case list.contains(waiting, pid) {
            True -> {
              append(run, failed(string.inspect(why)))
              wait_for_all(
                run,
                selector,
                list.filter(waiting, fn(p) { p != pid }),
                failed,
              )
            }
            False -> wait_for_all(run, selector, waiting, failed)
          }
        // A normal exit comes after the branch's result, which was handled.
        Fell(_) -> wait_for_all(run, selector, waiting, failed)
      }
  }
}
