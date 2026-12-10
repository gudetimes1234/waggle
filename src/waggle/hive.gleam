//// Many runs, one per id, the way LangGraph keeps one thread per
//// `thread_id`.
////
//// - **On demand.** A run starts the first time its id is woken, and replays
////   its log. An id that is asleep costs no process and no memory.
//// - **Idle stop.** A run stops by itself after a while with no messages and
////   no work in flight (60 seconds unless you set `idle_after`). The next
////   event for its id starts it again.
//// - **Supervised.** Runs live under an OTP supervisor. A run that crashes is
////   started again on its own and replays its log back to the same state.
////   The other runs keep going. Callers that wake a run while it restarts
////   wait for the new one.
//// - **One run per id.** The hive starts at most one run for an id, so one
////   process writes to each log.
////
//// ```gleam
//// import waggle
//// import waggle/disk
//// import waggle/hive
////
//// pub fn main() {
////   // One log file per id under ./runs.
////   let assert Ok(bees) =
////     hive.new(disk.logs("runs"), fn(_id) { 0 }, apply)
////     |> hive.idle_after(30_000)
////     |> hive.start
////
////   let assert Ok(Nil) = hive.append(bees, "match-42", 5)
////   let assert Ok(run) = hive.wake(bees, "match-42")
////   waggle.snapshot(run)
////   // -> 5, also after a crash or a restart of the program
//// }
//// ```

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Subject}
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import gleam/result
import waggle.{type Log, type Run}

/// How to start a hive. Make one with `new`.
pub opaque type Config(id, state, event) {
  Config(
    logs: fn(id) -> Log(event),
    init: fn(id) -> state,
    apply: fn(state, event) -> state,
    idle_ms: Int,
    intensity: Int,
    period: Int,
  )
}

/// A hive whose runs read their logs from `logs`, start from `init(id)` and
/// fold events with `apply`. Runs stop after 60 s idle. The supervisor gives up
/// after 100 restarts in 5 s, across all runs.
///
/// `logs` is `waggle.start_logs()` for memory or `disk.logs(dir)` for files.
///
/// ```gleam
/// hive.new(disk.logs("runs"), match.init, match.apply)
/// ```
pub fn new(
  logs: fn(id) -> Log(event),
  init: fn(id) -> state,
  apply: fn(state, event) -> state,
) -> Config(id, state, event) {
  Config(logs, init, apply, idle_ms: 60_000, intensity: 100, period: 5)
}

/// Stop a run after `ms` with no messages and no work in flight.
pub fn idle_after(
  config: Config(id, state, event),
  ms: Int,
) -> Config(id, state, event) {
  Config(..config, idle_ms: ms)
}

/// How many restarts, across all runs, the supervisor allows within `period`
/// seconds before it gives up and stops the hive. Stopping the hive stops
/// every run in it, and the process that started the hive with it.
pub fn restart_tolerance(
  config: Config(id, state, event),
  intensity intensity: Int,
  period period: Int,
) -> Config(id, state, event) {
  Config(..config, intensity:, period:)
}

/// A running hive.
pub opaque type Hive(id, state, event) {
  Hive(
    registry: Subject(Msg(id, state, event)),
    supervisor: factory.Supervisor(id, Run(state, event)),
  )
}

type Entry(state, event) {
  Live(run: Run(state, event), monitor: Monitor)
  /// Crashed; the supervisor is starting it again. Callers wait here.
  Restarting(
    waiting: List(Subject(Result(Run(state, event), actor.StartError))),
  )
}

type Msg(id, state, event) {
  Wake(id, reply: Subject(Result(Run(state, event), actor.StartError)))
  Register(id, Run(state, event))
  Down(process.Down)
  SetSupervisor(factory.Supervisor(id, Run(state, event)))
}

type Registry(id, state, event) {
  Registry(
    entries: Dict(id, Entry(state, event)),
    supervisor: Result(factory.Supervisor(id, Run(state, event)), Nil),
  )
}

/// Start the hive: a registry of runs and the supervisor they run under, both
/// linked to the caller.
pub fn start(
  config: Config(id, state, event),
) -> Result(Hive(id, state, event), actor.StartError) {
  use registry <- result.try(
    actor.new_with_initialiser(1000, fn(self) {
      let selector =
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down)
      Registry(dict.new(), Error(Nil))
      |> actor.initialised
      |> actor.selecting(selector)
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(registry_loop)
    |> actor.start,
  )
  let registry = registry.data

  use supervisor <- result.map(
    factory.worker_child(fn(id) {
      waggle.start_run(
        config.logs(id),
        config.init(id),
        config.apply,
        Some(config.idle_ms),
        // Every start, the supervisor's restarts included, tells the registry
        // where the run for this id now lives.
        fn(run) { process.send(registry, Register(id, run)) },
      )
    })
    |> factory.restart_tolerance(
      intensity: config.intensity,
      period: config.period,
    )
    |> factory.start,
  )
  process.send(registry, SetSupervisor(supervisor.data))
  Hive(registry, supervisor.data)
}

/// The run for `id`: the one already awake, or a new one that has replayed
/// the id's log. A run woken here won't stop for idleness for at least the
/// hive's idle time.
///
/// Waits up to 10 seconds (a long log takes a while to replay), then panics.
///
/// ```gleam
/// let assert Ok(run) = hive.wake(bees, "match-42")
/// waggle.background(run, fn() { ask_the_model("match-42") })
/// ```
pub fn wake(
  hive: Hive(id, state, event),
  id: id,
) -> Result(Run(state, event), actor.StartError) {
  process.call(hive.registry, 10_000, Wake(id, _))
}

/// Wake the run for `id` and append `event` to it.
///
/// ```gleam
/// let assert Ok(Nil) = hive.append(bees, "match-42", 5)
/// ```
pub fn append(
  hive: Hive(id, state, event),
  id: id,
  event: event,
) -> Result(Nil, actor.StartError) {
  use run <- result.map(wake(hive, id))
  waggle.append(run, event)
}

/// How many runs are awake right now. Runs that have stopped for idleness
/// aren't counted.
pub fn awake(hive: Hive(id, state, event)) -> Int {
  factory.count_children(hive.supervisor)
}

fn registry_loop(
  reg: Registry(id, state, event),
  msg: Msg(id, state, event),
) -> actor.Next(Registry(id, state, event), Msg(id, state, event)) {
  case msg {
    SetSupervisor(supervisor) ->
      actor.continue(Registry(..reg, supervisor: Ok(supervisor)))
    Wake(id, reply) -> actor.continue(wake_run(reg, id, reply))
    Register(id, run) -> actor.continue(register(reg, id, run))
    Down(down) -> actor.continue(went_down(reg, down))
  }
}

fn wake_run(
  reg: Registry(id, state, event),
  id: id,
  reply: Subject(Result(Run(state, event), actor.StartError)),
) -> Registry(id, state, event) {
  case dict.get(reg.entries, id) {
    Ok(Live(run, monitor)) ->
      case touch(run, monitor) {
        Ok(Nil) -> {
          process.send(reply, Ok(run))
          reg
        }
        // It stopped before it could answer. Its Down message was taken out
        // of the mailbox by `touch`, so handle it here, then try again.
        Error(down) -> wake_run(went_down(reg, down), id, reply)
      }
    Ok(Restarting(waiting)) -> set(reg, id, Restarting([reply, ..waiting]))
    Error(Nil) -> {
      let assert Ok(supervisor) = reg.supervisor
      case factory.start_child(supervisor, id) {
        Ok(started) -> {
          process.send(reply, Ok(started.data))
          set(reg, id, Live(started.data, process.monitor(started.pid)))
        }
        Error(error) -> {
          process.send(reply, Error(error))
          reg
        }
      }
    }
  }
}

// Ask the run for a snapshot. Any message resets its idle timer, so a run
// that answers stays awake for the hive's idle time from now.
fn touch(
  run: Run(state, event),
  monitor: Monitor,
) -> Result(Nil, process.Down) {
  let reply = process.new_subject()
  waggle.ask_snapshot(run, reply)
  let selector =
    process.new_selector()
    |> process.select_map(reply, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, Error)
  case process.selector_receive(selector, 5000) {
    Ok(answer) -> answer
    // Alive but stuck. Treat it as awake: the caller's own call will time out
    // if it really is stuck.
    Error(Nil) -> Ok(Nil)
  }
}

fn register(
  reg: Registry(id, state, event),
  id: id,
  run: Run(state, event),
) -> Registry(id, state, event) {
  case dict.get(reg.entries, id) {
    // Already stored when `wake` started it.
    Ok(Live(current, ..)) if current == run -> reg
    Ok(Restarting(waiting)) -> {
      list.each(waiting, process.send(_, Ok(run)))
      set(reg, id, Live(run, process.monitor(waggle.pid(run))))
    }
    // A restart whose Down message hasn't arrived yet, or a first start.
    _ -> set(reg, id, Live(run, process.monitor(waggle.pid(run))))
  }
}

fn went_down(
  reg: Registry(id, state, event),
  down: process.Down,
) -> Registry(id, state, event) {
  let pid = case down {
    process.ProcessDown(pid:, ..) -> Ok(pid)
    process.PortDown(..) -> Error(Nil)
  }
  let found =
    dict.to_list(reg.entries)
    |> list.find(fn(pair) {
      case pair.1 {
        Live(run, ..) -> Ok(waggle.pid(run)) == pid
        Restarting(..) -> False
      }
    })
  case found, down.reason {
    // Not the run we know for any id: an old one, already replaced.
    Error(Nil), _ -> reg
    // Stopped for idleness. The supervisor leaves it stopped.
    Ok(#(id, _)), process.Normal ->
      Registry(..reg, entries: dict.delete(reg.entries, id))
    // Crashed. The supervisor is starting it again, and will register it.
    Ok(#(id, _)), _ -> set(reg, id, Restarting([]))
  }
}

fn set(
  reg: Registry(id, state, event),
  id: id,
  entry: Entry(state, event),
) -> Registry(id, state, event) {
  Registry(..reg, entries: dict.insert(reg.entries, id, entry))
}
