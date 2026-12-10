//// Runs as BEAM processes: each run folds its event log into state, survives
//// a crash by replaying that log, answers questions while slow work is in
//// flight, and can race or gather several model calls in their own processes.
////
//// A log is two functions, `read` and `write`. The run is the only process
//// that writes to its log. A run can die and be started again against the
//// same log, and the state comes back by replaying the events.
////
//// `waggle/disk` keeps a log in a file, and `waggle/hive` runs one run per id
//// under a supervisor, starting each on demand and stopping it when idle.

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
pub type Log(event) {
  Log(read: fn() -> List(event), write: fn(event) -> Nil)
}

type LogMsg(key, event) {
  LogWrite(key, event)
  LogRead(key, reply: Subject(List(event)))
}

/// A log kept in memory, by a process of its own, so it outlives any run
/// that crashes. Gone when the program stops: use `waggle/disk` to keep it.
pub fn start_log() -> Result(Log(event), actor.StartError) {
  use logs <- result.map(start_logs())
  logs(Nil)
}

/// Many in-memory logs, one per key, kept by one process. Give it to
/// `waggle/hive` so each id gets its own log.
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

/// The state after the first `n` events, without starting a run.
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
pub fn history(
  log: Log(event),
  init: state,
  apply: fn(state, event) -> state,
) -> List(state) {
  [init, ..list.scan(log.read(), init, apply)]
}

/// Copy the first `n` events of `from` into `to`. A run started on `to` picks
/// up from step `n`, and whatever it does next leaves `from` alone.
pub fn fork(from: Log(event), n: Int, to: Log(event)) -> Nil {
  from.read() |> list.take(n) |> list.each(to.write)
}

// ---------------------------------------------------------------- the run

/// A handle to a running fold.
pub type Run(state, event) {
  Run(subject: Subject(RunMsg(state, event)), pid: Pid)
}

/// One step, as a subscriber sees it: the event and the state after it.
pub type Step(state, event) {
  Step(event: event, state: state)
}

/// Messages the run process understands.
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

/// Add an event. The run writes it to the log and folds it into state.
pub fn append(run: Run(state, event), event: event) -> Nil {
  process.send(run.subject, Append(event))
}

/// Read the current state. The run keeps answering while work is in flight.
pub fn snapshot(run: Run(state, event)) -> state {
  process.call(run.subject, 1000, Snapshot)
}

/// Get every step from now on: the event and the state after it, in order.
/// Call it from the process that will receive them.
pub fn subscribe(run: Run(state, event)) -> Subject(Step(state, event)) {
  let steps = process.new_subject()
  process.send(run.subject, Subscribe(steps))
  steps
}

/// Kill every background process this run started and has not finished.
pub fn cancel(run: Run(state, event)) -> Nil {
  process.send(run.subject, CancelAll)
}

/// Run slow work in its own process. The run keeps answering snapshots
/// meanwhile. When the work finishes, its result is appended.
pub fn background(run: Run(state, event), work: fn() -> event) -> Pid {
  let pid = process.spawn_unlinked(fn() { append(run, work()) })
  process.send(run.subject, Track(pid))
  pid
}

/// Start every candidate at once. The first result that `accept` allows is
/// appended, and the remaining candidates are killed. If none is accepted,
/// nothing is appended.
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
