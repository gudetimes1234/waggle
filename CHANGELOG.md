# Changelog

## 0.3.0 (in progress)

Shaped by the first app on waggle, coachd, which had built each of these by
hand. Breaking: 0.2.0 was never published. Each change below says how to
move code from 0.2.

### Events in an envelope, and built-in dedupe

- A log keeps `Logged(id, at, n, event)`. The run stamps `at` (ms, system
  time) and `n` (place in the log) when it writes the event; a replay reads
  them back, so `apply` stays pure. Migrate: drop hand-made `at` fields and
  `now_ms()` stamping; use `waggle.start_logged` / `hive.new_logged` for an
  `apply` that needs `at` or `id`.
- A run drops an event whose id it already has, before writing it, and
  answers `Ok` with its state. The ids come back on replay, so this holds
  across restarts; a dropped event doesn't bump `n` or reach followers.
  Migrate: remove `seen` sets from states and `applied` counters used to spot
  repeats.
- `waggle.append_with_id(run, id, event, timeout)` appends under your own id;
  `waggle.new_id()` makes one (26 characters, unique, sortable).
  `append`/`append_confirmed` use a new id each.
- `hive.append` retries (3 more tries unless `hive.append_retries`) on a run
  that died or didn't answer, under the same id, so it can't count twice.
  `hive.append_with(hive, id, event, event_id:, retries:, timeout:)` takes
  your own event id, so a client that resends is safe across restarts too.

### Logs and codecs

- `Log` is opaque. Read with `waggle.read(log)`, which returns
  `Result(List(Logged(e)), LogError)`; `waggle.read_contents` adds the entries
  it skipped. Build your own with `waggle.new_log(read:, write:)`; `write`
  returns a `Result`, and a refused write is `LogFailed(_)` for the append,
  with the event not applied (0.2 crashed the run). Migrate: `log.read()`
  becomes `waggle.read(log)`; `waggle.Log(read:, write:)` becomes
  `waggle.new_log(..)`.
- `disk` files are now checksummed frames holding the envelope. Reading never
  crashes: a write cut short at the end is left out, damaged bytes are skipped
  and reading resumes at the next good frame. Reading while a run writes is
  safe.
- Codecs: `disk.logs_with(dir, codec)` and `disk.log_with(path, codec)`, with
  `disk.terms()` (the default, Erlang terms), `disk.json(encode, decoder)`
  (gleam_json is now a dependency) or `disk.codec(encode:, decode:)`. An entry
  the codec can't decode is skipped and its id still counts
  (`disk.on_unknown(codec, disk.Skip)`, the default) or fails the read
  (`disk.Fail`). Migrate: an app that stored JSON text as its event type can
  store the event type itself with `disk.json`.
- 0.2 log files still read. Their frames have no envelope; with `terms()` and
  an unchanged event type they read as they are, with `id` `""`, `at` 0 and
  `n` their place in the file. With any other codec, or a changed type,
  `disk.legacy(codec, upgrade)` says how to turn each old event into a new one,
  with its id and time if it had them; 0.2 events written twice then count
  once. A 0.3 run can append to a 0.2 file. Migrate: nothing for `terms()`
  apps; apps that switch codec add `disk.legacy`.
- `disk.ids(dir)`, `disk.path(dir, id)` and `disk.id_of(file)` list and
  locate the logs `disk.logs` makes.
- `hive.events(hive, id)` reads an id's log without waking its run.
- `waggle.fold`, `waggle.steps` (and `_logged` versions) fold any list of
  events the way a run does, repeats skipped. `history`, `state_at` and
  `fork` return `Result`s; `state_at` counts by `n`. Migrate: a fake `Log`
  built to call `history` on a list becomes `waggle.steps(events, ..)`.

### Work you can stop and await

- `background`, `race`, `gather` and their `_with` versions return a `Work`,
  not a `Pid`. `waggle.stop(work)` and `waggle.stop_all(works)` stop it and
  wait for its cleanups; `waggle.await(work, timeout)` waits until it is over
  (its result or failure event is in the state by then). Migrate: keep the
  `Work` instead of the pid; replace hand-rolled monitors and kill-as-a-last-
  resort with `stop`.
- One failure type per kind, so `on_failure` has no unreachable arms:
  `BackgroundFailure` (`TimedOut`, `Crashed`), `RaceFailure` (`RaceTimedOut`,
  `NoneAccepted`), `BranchFailure` (`BranchTimedOut`, `BranchCrashed`).
  `Ending` and `Cancelled` are gone (stopped work appends nothing). Migrate:
  match the kind's own type in `on_failure`.
- `gather_with(run, branches, done, options)`: a timeout for the whole
  gather; branches still running then append their `on_failure` event with
  `BranchTimedOut`, and `done` comes last.
- `race` has no 60 s limit any more. Migrate: `race_with(.., options() |>
  timeout(60_000))` to keep it.
- `hive.cancel(hive, id)` stops all work for an id, including work started by
  an earlier run of it, and waits for the cleanups. `hive.stop(hive)` stops
  all work, waits, and stops the hive. Migrate: drop lists of watcher pids
  and copies of waggle's stop message.

### One error type, and a tidier API

- `RunError` is the error for `start`, `start_log(s)`, `wake`, `append`,
  `get`, `subscribe` and `hive.start`: `RunDown`, `NoReply`, `StartFailed`,
  `LogFailed(LogError)`, `HiveStopped`. `actor.StartError` no longer appears;
  `NotStarted` is gone. `waggle.describe_error` turns one into a sentence.
  Migrate: match the new variants; `NotStarted(_)` is `HiveStopped`,
  `StartFailed(_)` or `NoReply` (a wake that timed out).
- `waggle.snapshot` returns `Result(state, RunError)` (5 s) instead of
  panicking. Migrate: `waggle.snapshot(run)` becomes
  `let assert Ok(state) = waggle.snapshot(run)` or a `case`.
- One update type: `Step` and `waggle.subscribe` are gone; `follow` and
  `hive.subscribe` send `Applied(logged:, state:)` (the event in its
  envelope, `logged.n` its place) and `Current(n:, state:)`. Migrate:
  `Applied(n:, event:, state:)` becomes `Applied(Logged(n:, event:, ..),
  state:)`; `waggle.subscribe(run)` becomes `waggle.follow(run, timeout)`.
- `waggle.follow_into(run, subject, timeout)` and `waggle.unfollow` are
  public: one subject can follow many runs.
- `waggle.id(run)` (the hive id it was woken for) and `waggle.n(run)`.
- Hive timeouts on the config: `wake_timeout`, `append_timeout`,
  `get_timeout`, and `append_retries`.
- The functions only `waggle/hive` uses are gone from `waggle` (moved behind
  `waggle/internal`), except one `@internal` entry point.

The version in `gleam.toml` is still 0.2.0; it moves to 0.3.0 with the docs
wave.

## 0.2.0

### Breaking

- `hive.append` waits for the run to confirm the event and returns the
  state after it: `Result(state, waggle.RunError)` instead of
  `Result(Nil, actor.StartError)`. `let assert Ok(Nil) = hive.append(..)`
  becomes `let assert Ok(_) = hive.append(..)`. A run that dies before it
  confirms gets the event once more on the run that replaced it, so an event
  can land twice: skip repeated ids in `apply` when it must count once.
- `hive.start` no longer links the hive to the caller. A supervisor that
  gives up (`restart_tolerance`) stops the hive and leaves the caller
  running; calls on the stopped hive return errors. A caller that crashes
  still takes the hive down. A caller that returns normally leaves it
  running, as before.
- `hive.wake` returns `Error(InitTimeout)` instead of panicking when the
  hive doesn't answer in 10 s, and `Error(InitFailed(_))` once the hive has
  stopped.
- `background` and `race` return the pid of the process that watches the
  work, not of the work itself. Killing it still kills the work.
- `race` gives the whole race 60 s, then kills the candidates still running
  (it used to wait up to 60 s for each answer and leave stragglers running).
  A candidate that crashes now counts as rejected at once.

### Added

- `waggle.append_confirmed(run, event, timeout)`: returns once the event is
  in the log and the state, or `RunDown`, `NoReply` or `NotStarted`. Runs in
  a hive retry once on the run that replaced them.
- `waggle.snapshot_within(run, timeout)` and `hive.get(hive, id)`: read the
  state without panicking.
- `waggle.follow(run, timeout)`: subscribe and get the current state in one
  step, as `#(n, state, updates)`. `updates` receives `Applied(n, event,
  state)`.
- `hive.subscribe(hive, id)` and `hive.unsubscribe`: subscriptions the hive
  keeps per id and attaches to every new run for it, after crashes and idle
  stops. A run that replaced a crashed one sends `Current(n, state)` first.
- `hive.is_running(hive)`.
- `waggle.background_with` and `waggle.race_with`, with `waggle.options()`,
  `timeout`, `on_cancel` and `on_failure`; `waggle.defer_cleanup` for
  cleanups the work only learns of while it runs (an OS process id). Cleanups
  run when work is cancelled, times out, crashes or loses a race.
- `waggle.log_to_stderr()`: under `-noshell`, OTP prints crash and
  supervisor reports on stdout; this moves them to stderr.

### Changed

- Results of `background`, `race` and `gather` are appended with
  `append_confirmed`, so a result for a hive run that crashed meanwhile goes
  to the run that replaced it.
- `cancel` reaches `race` candidates through the race's watcher, which the
  run now tracks, and runs the cleanups of cancelled work.
- `waggle.append` and `waggle.subscribe` are unchanged, and their docs say
  what they don't guarantee.

## 0.1.0

- First release.
