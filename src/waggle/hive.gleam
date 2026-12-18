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
//// - **Safe appends.** `append` returns once the event is in the log and the
////   state. Each event has an id, and a run drops an id it already has, so
////   `append` retries a run that died on the run that replaced it without
////   counting the event twice.
//// - **Lasting subscriptions.** `subscribe` keeps going across crashes and
////   idle stops: the hive attaches it to each new run for the id.
//// - **Work you can stop.** `cancel` stops the work started for an id, by
////   this run or one before it; `stop` stops all of it and the hive.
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
////   let assert Ok(5) = hive.append(bees, "match-42", 5)
////   hive.get(bees, "match-42")
////   // -> Ok(5), also after a crash or a restart of the program
//// }
//// ```

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor as factory
import gleam/result
import waggle.{
  type Log, type LogError, type Logged, type Run, type RunError, type Update,
  type Work,
}
import waggle/internal

type Control(state, event) =
  internal.Control(#(Int, state), Update(state, event))

/// How to start a hive. Make one with `new`.
pub opaque type Config(id, state, event) {
  Config(
    logs: fn(id) -> Log(event),
    init: fn(id) -> state,
    apply: fn(state, Logged(event)) -> state,
    idle_ms: Int,
    intensity: Int,
    period: Int,
    wake_ms: Int,
    append_ms: Int,
    get_ms: Int,
    retries: Int,
  )
}

/// A hive whose runs read their logs from `logs`, start from `init(id)` and
/// fold events with `apply`.
///
/// Unless you change them: runs stop after 60 s idle; the supervisor gives
/// up after 100 restarts in 5 s, across all runs; `wake` waits 10 s, `append`
/// and `get` 5 s, and `append` tries 3 more times after a failed try.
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
  new_logged(logs, init, fn(state, logged) { apply(state, logged.event) })
}

/// `new` with an `apply` that gets the whole envelope, `waggle.Logged`, for
/// a state that needs to know when each event happened.
///
/// ```gleam
/// fn apply(state: Match, logged: waggle.Logged(Event)) -> Match {
///   Match(..fold_event(state, logged.event), last_seen: logged.at)
/// }
///
/// hive.new_logged(disk.logs("runs"), match.init, apply)
/// ```
pub fn new_logged(
  logs: fn(id) -> Log(event),
  init: fn(id) -> state,
  apply: fn(state, Logged(event)) -> state,
) -> Config(id, state, event) {
  Config(
    logs:,
    init:,
    apply:,
    idle_ms: 60_000,
    intensity: 100,
    period: 5,
    wake_ms: 10_000,
    append_ms: 5000,
    get_ms: 5000,
    retries: 3,
  )
}

/// Stop a run after `ms` with no messages and no work in flight.
pub fn idle_after(
  config: Config(id, state, event),
  ms: Int,
) -> Config(id, state, event) {
  Config(..config, idle_ms: ms)
}

/// How many restarts, across all runs, the supervisor allows within `period`
/// seconds before it gives up. Giving up stops the hive and every run in it;
/// the process that started the hive carries on (see `start`), and calls on
/// the stopped hive return `HiveStopped`.
///
/// A run whose `apply` crashes on an event in its log crashes again on every
/// replay, so it uses up the restarts quickly. Keep the limit low to find
/// that sooner, or high if many runs crash for reasons that pass.
///
/// ```gleam
/// hive.new(logs, init, apply)
/// |> hive.restart_tolerance(intensity: 10, period: 60)
/// ```
pub fn restart_tolerance(
  config: Config(id, state, event),
  intensity intensity: Int,
  period period: Int,
) -> Config(id, state, event) {
  Config(..config, intensity:, period:)
}

/// How long `wake`, and every call that wakes a run, waits for the run to
/// start: a long log takes a while to replay. 10 s unless set.
pub fn wake_timeout(
  config: Config(id, state, event),
  ms: Int,
) -> Config(id, state, event) {
  Config(..config, wake_ms: ms)
}

/// How long one try of `append` waits for the run to confirm. 5 s unless
/// set.
pub fn append_timeout(
  config: Config(id, state, event),
  ms: Int,
) -> Config(id, state, event) {
  Config(..config, append_ms: ms)
}

/// How long `get` and `subscribe` wait for the run to answer. 5 s unless
/// set.
pub fn get_timeout(
  config: Config(id, state, event),
  ms: Int,
) -> Config(id, state, event) {
  Config(..config, get_ms: ms)
}

/// How many more times `append` tries after a try fails (the run died, or
/// didn't answer in time). 3 unless set. Retrying is safe: every try carries
/// the same event id, and a run drops an id it already has.
pub fn append_retries(
  config: Config(id, state, event),
  retries: Int,
) -> Config(id, state, event) {
  Config(..config, retries:)
}

/// A running hive.
pub opaque type Hive(id, state, event) {
  Hive(
    registry: Subject(Msg(id, state, event)),
    registry_pid: Pid,
    supervisor: factory.Supervisor(
      id,
      #(Run(state, event), Control(state, event)),
    ),
    supervisor_pid: Pid,
    keeper: Pid,
    logs: fn(id) -> Log(event),
    wake_ms: Int,
    append_ms: Int,
    get_ms: Int,
    retries: Int,
  )
}

type Entry(state, event) {
  Live(run: Run(state, event), control: Control(state, event), monitor: Monitor)
  /// Crashed; the supervisor is starting it again. Callers wait here.
  Restarting(waiting: List(Subject(Result(Run(state, event), RunError))))
}

type Msg(id, state, event) {
  Wake(id, reply: Subject(Result(Run(state, event), RunError)))
  Register(id, Run(state, event), Control(state, event))
  Down(process.Down)
  SetSupervisor(
    factory.Supervisor(id, #(Run(state, event), Control(state, event))),
  )
  Follow(id, Subject(Update(state, event)), reply: Subject(Nil))
  Unfollow(id, Subject(Update(state, event)))
  /// Work started on a run for `id`, and the process that watches it.
  TrackWork(id, Work, Pid)
  /// The work still running for an id, or for every id.
  Works(Option(id), reply: Subject(List(Work)))
}

type Registry(id, state, event) {
  Registry(
    entries: Dict(id, Entry(state, event)),
    supervisor: Result(
      factory.Supervisor(id, #(Run(state, event), Control(state, event))),
      Nil,
    ),
    /// Lasting subscriptions per id, attached to every new run for the id.
    followers: Dict(id, List(Subject(Update(state, event)))),
    /// Work in flight per id, from any run of that id, by watcher pid.
    works: Dict(Pid, #(id, Work)),
  )
}

/// Start the hive: a registry of runs and the supervisor they run under.
///
/// The hive is not linked to the caller. If the supervisor gives up (see
/// `restart_tolerance`), the hive stops and the caller carries on: calls
/// return `HiveStopped` from then on, and `is_running` returns `False`. The
/// other way round, a caller that crashes or is killed takes the hive down
/// with it, as a link would; a caller that returns normally leaves the hive
/// running. `stop` stops it on purpose.
pub fn start(
  config: Config(id, state, event),
) -> Result(Hive(id, state, event), RunError) {
  let owner = process.self()
  let handoff = process.new_subject()
  // The keeper owns the registry and the supervisor (both linked to it), so
  // when the supervisor gives up, the keeper and the registry go with it, and
  // the caller doesn't.
  let keeper =
    process.spawn_unlinked(fn() {
      let started = start_parts(config, process.self())
      process.send(handoff, started)
      case started {
        Ok(_) -> keep(owner)
        Error(_) -> Nil
      }
    })
  let monitor = process.monitor(keeper)
  let selector =
    process.new_selector()
    |> process.select(handoff)
    |> process.select_specific_monitor(monitor, fn(down) {
      Error(waggle.StartFailed(
        "the hive crashed while starting: " <> describe_down(down),
      ))
    })
  let started = case process.selector_receive(selector, 10_000) {
    Ok(started) -> started
    Error(Nil) -> Error(waggle.StartFailed("the hive took over 10 s to start"))
  }
  process.demonitor_process(monitor)
  started
}

fn describe_down(down: process.Down) -> String {
  case down.reason {
    process.Normal -> "stopped"
    process.Killed -> "killed"
    process.Abnormal(_) -> "crashed"
  }
}

fn keep(owner: Pid) -> Nil {
  let monitor = process.monitor(owner)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  case process.selector_receive_forever(selector) {
    process.Normal -> process.sleep_forever()
    _ -> exit_shutdown()
  }
}

@external(erlang, "waggle_ffi", "exit_shutdown")
fn exit_shutdown() -> Nil

@external(erlang, "waggle_ffi", "shutdown")
fn shutdown(pid: Pid) -> Nil

@external(erlang, "waggle_ffi", "id_text")
fn id_text(id: id) -> String

fn start_parts(
  config: Config(id, state, event),
  keeper: Pid,
) -> Result(Hive(id, state, event), RunError) {
  use registry <- result.try(
    actor.new_with_initialiser(1000, fn(self) {
      let selector =
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down)
      Registry(dict.new(), Error(Nil), dict.new(), dict.new())
      |> actor.initialised
      |> actor.selecting(selector)
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(registry_loop)
    |> actor.start
    |> result.map_error(fn(_) {
      waggle.StartFailed("the hive's registry didn't start")
    }),
  )
  let registry_pid = registry.pid
  let registry = registry.data

  use supervisor <- result.map(
    factory.worker_child(fn(id) {
      waggle.start_run(
        config.logs(id),
        config.init(id),
        config.apply,
        internal.Hooks(
          id: id_text(id),
          idle_ms: Some(config.idle_ms),
          // A confirmed call that finds this run down asks the hive for the
          // run that replaced it.
          rewake: Some(fn() {
            wake_with(registry, registry_pid, id, config.wake_ms)
          }),
          // Every start, the supervisor's restarts included, tells the
          // registry where the run for this id now lives.
          on_start: fn(run, control) {
            process.send(registry, Register(id, run, control))
          },
          on_work: fn(work, watcher) {
            process.send(registry, TrackWork(id, work, watcher))
          },
        ),
      )
    })
    |> factory.restart_tolerance(
      intensity: config.intensity,
      period: config.period,
    )
    |> factory.start
    |> result.map_error(fn(_) {
      waggle.StartFailed("the hive's supervisor didn't start")
    }),
  )
  process.send(registry, SetSupervisor(supervisor.data))
  Hive(
    registry:,
    registry_pid:,
    supervisor: supervisor.data,
    supervisor_pid: supervisor.pid,
    keeper:,
    logs: config.logs,
    wake_ms: config.wake_ms,
    append_ms: config.append_ms,
    get_ms: config.get_ms,
    retries: config.retries,
  )
}

/// The run for `id`: the one already awake, or a new one that has replayed
/// the id's log. A run woken here won't stop for idleness for at least the
/// hive's idle time.
///
/// Waits up to the wake timeout (10 s unless set with `wake_timeout`; a long
/// log takes a while to replay), then returns `Error(NoReply)`. Returns
/// `Error(HiveStopped)` once the hive has stopped, and `Error(StartFailed(_))`
/// if the run couldn't start (its log couldn't be read).
///
/// ```gleam
/// let assert Ok(run) = hive.wake(bees, "match-42")
/// waggle.background(run, fn() { ask_the_model("match-42") })
/// ```
pub fn wake(
  hive: Hive(id, state, event),
  id: id,
) -> Result(Run(state, event), RunError) {
  wake_with(hive.registry, hive.registry_pid, id, hive.wake_ms)
}

fn wake_with(
  registry: Subject(Msg(id, state, event)),
  registry_pid: Pid,
  id: id,
  timeout: Int,
) -> Result(Run(state, event), RunError) {
  call_registry(registry, registry_pid, timeout, Wake(id, _))
  |> result.flatten
}

fn call_registry(
  registry: Subject(Msg(id, state, event)),
  registry_pid: Pid,
  timeout: Int,
  make: fn(Subject(reply)) -> Msg(id, state, event),
) -> Result(reply, RunError) {
  let reply = process.new_subject()
  let monitor = process.monitor(registry_pid)
  process.send(registry, make(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(waggle.HiveStopped)
    })
  let answer = case process.selector_receive(selector, timeout) {
    Ok(answer) -> answer
    Error(Nil) -> Error(waggle.NoReply)
  }
  process.demonitor_process(monitor)
  answer
}

/// Wake the run for `id`, append `event` to it under a new event id, and
/// wait until it is in the log and the state. Returns the state after it.
///
/// A try that fails because the run died or didn't answer in time is tried
/// again, on the run that replaced it, as many times as `append_retries`
/// says (3 unless set). Every try carries the same event id, and a run drops
/// an id it already has, so the event counts once however many tries it
/// takes.
///
/// ```gleam
/// let assert Ok(5) = hive.append(bees, "match-42", 5)
/// ```
pub fn append(
  hive: Hive(id, state, event),
  id: id,
  event: event,
) -> Result(state, RunError) {
  append_with(
    hive,
    id,
    event,
    event_id: waggle.new_id(),
    retries: hive.retries,
    timeout: hive.append_ms,
  )
}

/// `append` with an event id of your own, and your own retries and timeout
/// for each try.
///
/// Your own id makes the append safe to repeat across calls, not only
/// within one: a client that resends an event after the program restarted
/// passes the id the event had the first time, and the run drops it if it
/// is in the log already. An empty `event_id` gets a new one.
///
/// ```gleam
/// // The TUI sends each event with an id; a resend is harmless.
/// hive.append_with(
///   bees,
///   concept,
///   event,
///   event_id: event.id,
///   retries: 10,
///   timeout: 2000,
/// )
/// ```
pub fn append_with(
  hive: Hive(id, state, event),
  id: id,
  event: event,
  event_id event_id: String,
  retries retries: Int,
  timeout timeout: Int,
) -> Result(state, RunError) {
  let event_id = case event_id {
    "" -> waggle.new_id()
    _ -> event_id
  }
  try_append(hive, id, event, event_id, retries, timeout, 1)
}

fn try_append(
  hive: Hive(id, state, event),
  id: id,
  event: event,
  event_id: String,
  retries: Int,
  timeout: Int,
  attempt: Int,
) -> Result(state, RunError) {
  let answer = {
    use run <- result.try(wake(hive, id))
    waggle.append_with_id(run, event_id, event, timeout)
  }
  case answer {
    Ok(state) -> Ok(state)
    Error(waggle.HiveStopped) -> Error(waggle.HiveStopped)
    Error(_) if retries > 0 -> {
      // A run that crashed is being restarted; give it a moment.
      process.sleep(attempt * 5)
      try_append(hive, id, event, event_id, retries - 1, timeout, attempt + 1)
    }
    Error(error) -> Error(error)
  }
}

/// The current state for `id`, waking its run if needed. Retries once on the
/// next run if the run dies before it answers.
pub fn get(hive: Hive(id, state, event), id: id) -> Result(state, RunError) {
  use run <- result.try(wake(hive, id))
  waggle.snapshot_within(run, hive.get_ms)
}

/// Every event in the log for `id`, read without waking its run (a sleeping
/// id stays asleep). Safe while the run writes: you get the events written
/// before the read.
///
/// ```gleam
/// let assert Ok(events) = hive.events(bees, "match-42")
/// waggle.steps(events, 0, apply)
/// ```
pub fn events(
  hive: Hive(id, state, event),
  id: id,
) -> Result(List(Logged(event)), LogError) {
  waggle.read(hive.logs(id))
}

/// Subscribe to `id` for as long as the calling process lives, or until
/// `unsubscribe`. Returns `#(n, state, updates)` as `waggle.follow` does:
/// the state after event `n`, and a subject that gets an `Applied` for every
/// event after it.
///
/// The hive keeps the subscription, not the run, and attaches it to every
/// new run for the id before that run takes any event. A run woken after an
/// idle stop carries on with `Applied` where the old one ended. A run that
/// replaced a crashed one first sends `Current(n, state)`: a step the crashed
/// run applied but never sent is folded into it. Skip any update whose `n`
/// you've already seen.
///
/// ```gleam
/// let assert Ok(#(_n, _state, updates)) = hive.subscribe(bees, "match-42")
/// let assert Ok(_) = hive.append(bees, "match-42", 5)
/// process.receive(updates, 1000)
/// // -> Ok(Applied(Logged(n: 1, event: 5, ..), state: 5))
/// ```
pub fn subscribe(
  hive: Hive(id, state, event),
  id: id,
) -> Result(#(Int, state, Subject(Update(state, event))), RunError) {
  let updates = process.new_subject()
  use Nil <- result.try(
    call_registry(hive.registry, hive.registry_pid, hive.wake_ms, Follow(
      id,
      updates,
      _,
    )),
  )
  use #(n, state) <- result.map(attach_now(hive, id, updates, 1))
  #(n, state, updates)
}

fn attach_now(
  hive: Hive(id, state, event),
  id: id,
  updates: Subject(Update(state, event)),
  attempt: Int,
) -> Result(#(Int, state), RunError) {
  use run <- result.try(wake(hive, id))
  case waggle.follow_into(run, updates, hive.get_ms) {
    // The run died before it answered. The hive attaches the subscription to
    // the next run anyway; this asks that run for the state to return.
    Error(waggle.RunDown(_)) if attempt < 2 ->
      attach_now(hive, id, updates, attempt + 1)
    answer -> answer
  }
}

/// End a subscription made with `subscribe`. Updates already sent stay in
/// the subscriber's mailbox.
pub fn unsubscribe(
  hive: Hive(id, state, event),
  id: id,
  updates: Subject(Update(state, event)),
) -> Nil {
  process.send(hive.registry, Unfollow(id, updates))
}

/// Stop the work started for `id` (`background`, `race`, `gather`) that is
/// still running, whichever run of the id started it: the one awake now, or
/// one that crashed or stopped since. Returns once every piece has run its
/// cleanups. Nothing is appended for stopped work. Doesn't wake the run.
///
/// ```gleam
/// // The person left the page: stop the model calls for it.
/// hive.cancel(bees, "match-42")
/// ```
pub fn cancel(hive: Hive(id, state, event), id: id) -> Nil {
  case
    call_registry(hive.registry, hive.registry_pid, 5000, Works(Some(id), _))
  {
    Ok(works) -> waggle.stop_all(works)
    Error(_) -> Nil
  }
}

/// Stop the hive: stop all work in flight and wait for its cleanups, then
/// stop every run, the supervisor and the registry. Calls on the hive
/// return `HiveStopped` afterwards. Events already confirmed are in the
/// logs; a new hive on the same logs carries on from them.
///
/// ```gleam
/// // Quitting: kill the CLIs the runs started, then exit.
/// hive.stop(bees)
/// ```
pub fn stop(hive: Hive(id, state, event)) -> Nil {
  case call_registry(hive.registry, hive.registry_pid, 5000, Works(None, _)) {
    Ok(works) -> waggle.stop_all(works)
    Error(_) -> Nil
  }
  let watched =
    [hive.keeper, hive.registry_pid, hive.supervisor_pid]
    |> list.map(process.monitor)
  shutdown(hive.keeper)
  list.each(watched, fn(monitor) {
    let selector =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
    let _ = process.selector_receive(selector, 5000)
    process.demonitor_process(monitor)
  })
}

/// How many runs are awake right now. Runs that have stopped for idleness
/// aren't counted. 0 once the hive has stopped.
pub fn awake(hive: Hive(id, state, event)) -> Int {
  case rescue(fn() { factory.count_children(hive.supervisor) }) {
    Ok(count) -> count
    Error(_) -> 0
  }
}

@external(erlang, "waggle_ffi", "rescue")
fn rescue(f: fn() -> a) -> Result(a, String)

/// Whether the hive is still running. It stops when its supervisor gives up
/// (see `restart_tolerance`), when the process that started it crashes, or
/// with `stop`.
pub fn is_running(hive: Hive(id, state, event)) -> Bool {
  process.is_alive(hive.registry_pid) && process.is_alive(hive.supervisor_pid)
}

fn registry_loop(
  reg: Registry(id, state, event),
  msg: Msg(id, state, event),
) -> actor.Next(Registry(id, state, event), Msg(id, state, event)) {
  case msg {
    SetSupervisor(supervisor) ->
      actor.continue(Registry(..reg, supervisor: Ok(supervisor)))
    Wake(id, reply) -> actor.continue(wake_run(reg, id, reply))
    Register(id, run, control) ->
      actor.continue(register(reg, id, run, control))
    Down(down) -> actor.continue(went_down(reg, down))
    Follow(id, updates, reply) -> {
      // Watch the subscriber, so its subscription goes when it does.
      case process.subject_owner(updates) {
        Ok(owner) -> {
          process.monitor(owner)
          Nil
        }
        Error(Nil) -> Nil
      }
      let followers =
        dict.upsert(reg.followers, id, fn(existing) {
          [updates, ..option.unwrap(existing, [])]
        })
      process.send(reply, Nil)
      actor.continue(Registry(..reg, followers:))
    }
    Unfollow(id, updates) -> {
      case dict.get(reg.entries, id) {
        Ok(Live(run, ..)) -> waggle.unfollow(run, updates)
        _ -> Nil
      }
      actor.continue(remove_follower(reg, id, updates))
    }
    TrackWork(id, work, watcher) -> {
      // Its Down message removes it again.
      process.monitor(watcher)
      actor.continue(
        Registry(..reg, works: dict.insert(reg.works, watcher, #(id, work))),
      )
    }
    Works(which, reply) -> {
      let works =
        dict.values(reg.works)
        |> list.filter(fn(pair) {
          case which {
            Some(id) -> pair.0 == id
            None -> True
          }
        })
        |> list.map(fn(pair) { pair.1 })
      process.send(reply, works)
      actor.continue(reg)
    }
  }
}

fn remove_follower(
  reg: Registry(id, state, event),
  id: id,
  updates: Subject(Update(state, event)),
) -> Registry(id, state, event) {
  let left =
    dict.get(reg.followers, id)
    |> result.unwrap([])
    |> list.filter(fn(f) { f != updates })
  let followers = case left {
    [] -> dict.delete(reg.followers, id)
    _ -> dict.insert(reg.followers, id, left)
  }
  Registry(..reg, followers:)
}

// Hand the id's lasting subscriptions to a run that has just started. The
// registry does this before anyone else learns of the run, so the run gets
// them before any event from a caller.
//
// `announce` is set for a run that replaced a crashed one, which may have
// applied steps it never sent: the new run sends its state first.
fn attach_followers(
  reg: Registry(id, state, event),
  id: id,
  control: Control(state, event),
  announce: Bool,
) -> Nil {
  dict.get(reg.followers, id)
  |> result.unwrap([])
  |> list.each(control.attach(_, announce))
}

fn wake_run(
  reg: Registry(id, state, event),
  id: id,
  reply: Subject(Result(Run(state, event), RunError)),
) -> Registry(id, state, event) {
  case dict.get(reg.entries, id) {
    Ok(Live(run, control, monitor)) ->
      case touch(control, monitor) {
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
          let #(run, control) = started.data
          attach_followers(reg, id, control, False)
          process.send(reply, Ok(run))
          set(reg, id, Live(run, control, process.monitor(started.pid)))
        }
        Error(error) -> {
          process.send(reply, Error(describe_start(error)))
          reg
        }
      }
    }
  }
}

fn describe_start(error: actor.StartError) -> RunError {
  case error {
    actor.InitTimeout ->
      waggle.StartFailed("the replay took longer than 10 seconds")
    actor.InitFailed(reason) -> waggle.StartFailed(reason)
    actor.InitExited(_) -> waggle.StartFailed("crashed while starting")
  }
}

// Ask the run for a snapshot. Any message resets its idle timer, so a run
// that answers stays awake for the hive's idle time from now.
fn touch(
  control: Control(state, event),
  monitor: Monitor,
) -> Result(Nil, process.Down) {
  let reply = process.new_subject()
  control.ask(reply)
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
  control: Control(state, event),
) -> Registry(id, state, event) {
  let stored = case dict.get(reg.entries, id) {
    Ok(Live(current, ..)) -> waggle.pid(current) == waggle.pid(run)
    _ -> False
  }
  case dict.get(reg.entries, id) {
    // Already stored when `wake` started it.
    _ if stored -> reg
    Ok(Restarting(waiting)) -> {
      attach_followers(reg, id, control, True)
      list.each(waiting, process.send(_, Ok(run)))
      set(reg, id, Live(run, control, process.monitor(waggle.pid(run))))
    }
    // A restart whose Down message hasn't arrived yet, or a first start.
    _ -> {
      attach_followers(reg, id, control, True)
      set(reg, id, Live(run, control, process.monitor(waggle.pid(run))))
    }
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
    // Not the run we know for any id: an old one, already replaced, a piece
    // of work that ended, or a subscriber that has gone.
    Error(Nil), _ -> drop_works_of(drop_followers_of(reg, pid), pid)
    // Stopped for idleness. The supervisor leaves it stopped.
    Ok(#(id, _)), process.Normal ->
      Registry(..reg, entries: dict.delete(reg.entries, id))
    // Crashed. The supervisor is starting it again, and will register it.
    Ok(#(id, _)), _ -> set(reg, id, Restarting([]))
  }
}

fn drop_followers_of(
  reg: Registry(id, state, event),
  pid: Result(Pid, Nil),
) -> Registry(id, state, event) {
  let followers =
    dict.fold(reg.followers, dict.new(), fn(kept, id, subjects) {
      case list.filter(subjects, fn(s) { process.subject_owner(s) != pid }) {
        [] -> kept
        left -> dict.insert(kept, id, left)
      }
    })
  Registry(..reg, followers:)
}

fn drop_works_of(
  reg: Registry(id, state, event),
  pid: Result(Pid, Nil),
) -> Registry(id, state, event) {
  case pid {
    Ok(pid) -> Registry(..reg, works: dict.delete(reg.works, pid))
    Error(Nil) -> reg
  }
}

fn set(
  reg: Registry(id, state, event),
  id: id,
  entry: Entry(state, event),
) -> Registry(id, state, event) {
  Registry(..reg, entries: dict.insert(reg.entries, id, entry))
}
