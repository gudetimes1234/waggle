# Upgrading from 0.1 or 0.2

waggle 0.3 changes most signatures. The compiler finds every place that needs
a change; this page says what to write instead, in the order the errors tend
to come. 0.2.0 was never published to Hex, so from Hex you come from 0.1.0:
read every section. If you used 0.2 from git, skip the ones marked "0.1".
The [changelog](https://hexdocs.pm/waggle/changelog.html) lists every change.

Code before the change is marked with the version it is for; code after it
is 0.3, and compiles.

## Requirements

- Erlang/OTP 27 or later. waggle now depends on `gleam_json` 3, which uses
  OTP's own `json` module.
- `waggle/command`, `waggle/process` and the OS process checks in
  `waggle/testing` are new and run on Linux and macOS only.

Log files written by 0.1 and 0.2 still read, so there is nothing to convert.
Once a 0.3 run has appended to a file, 0.1 and 0.2 can no longer read it.

## One error type

`actor.StartError` no longer appears. `start_log`, `start_logs`, `start`,
`hive.start`, `hive.wake`, `hive.append`, `hive.get` and `hive.subscribe` all
return `waggle.RunError`: `RunDown`, `NoReply`, `StartFailed`,
`LogFailed(LogError)` or `HiveStopped`. `waggle.describe_error` turns one
into a sentence. 0.2's `NotStarted(_)` is `HiveStopped`, `StartFailed(_)`,
or `NoReply` for a wake that timed out.

<!-- not compiled -->
```gleam
// 0.1: hive.append returned Result(Nil, actor.StartError)
let assert Ok(Nil) = hive.append(bees, "match-42", 5)
```

```gleam
// 0.3: the state after the event, once it is in the log
let assert Ok(total) = hive.append(bees, "match-42", 5)
case hive.wake(bees, "match-42") {
  Ok(run) -> Ok(run)
  Error(error) -> Error(waggle.describe_error(error))
}
```

## `snapshot` returns a `Result`

It used to panic when the run didn't answer. It waits 5 s;
`snapshot_within(run, timeout)` waits as long as you say.

<!-- not compiled -->
```gleam
// 0.1 and 0.2
let total = waggle.snapshot(run)
```

```gleam
// 0.3
let assert Ok(total) = waggle.snapshot(run)
```

## Events in an envelope

A log keeps `Logged(id:, at:, n:, event:)`. The run stamps `at` (ms since
the epoch) and `n` (the event's place in the log) when it writes the event,
and a replay reads them back. Drop `at` fields you stamped by hand, and
start the run with `waggle.start_logged` or `hive.new_logged` if `apply`
needs them:

```gleam
pub fn apply(state: Match, logged: waggle.Logged(Event)) -> Match {
  case logged.event {
    Decided(same:) -> Match(..state, decided: Ok(same), decided_at: logged.at)
    _ -> state
  }
}
```

A run drops an event whose id it already has, across restarts too, so
`apply` never sees a repeat: remove `seen` sets from your states. For an
event that comes with an id of its own (a client's request id), pass it with
`waggle.append_with_id` or `hive.append_with_id`.

## Logs are opaque

`Log` was a record of two functions; now it is opaque. Read one with
`waggle.read`, and build your own with `waggle.new_log`, whose functions
return `Result`s.

<!-- not compiled -->
```gleam
// 0.1 and 0.2
let events = log.read()
let mine =
  waggle.Log(read: fn() { db_all() }, write: fn(event) { db_insert(event) })
```

```gleam
// 0.3
let assert Ok(logged) = waggle.read(log)
let events = list.map(logged, fn(logged) { logged.event })
let mine =
  waggle.new_log(
    read: fn() { Ok(waggle.Contents(events: db_all(), skipped: [])) },
    write: fn(logged) { db_insert(logged) },
  )
```

`state_at`, `history` and `fork` return `Result`s too, and `state_at` counts
by `n`. A fake `Log` built only to call `history` on a list becomes
`waggle.steps(events, init, apply)` or `waggle.fold`.

<!-- not compiled -->
```gleam
// 0.1 and 0.2
let past = waggle.state_at(log, 0, apply, 2)
waggle.fork(log, 2, other)
```

```gleam
// 0.3
let assert Ok(past) = waggle.state_at(log, 0, apply, 2)
let assert Ok(Nil) = waggle.fork(log, 2, other)
```

## `Work` instead of a `Pid`

`background`, `race`, `gather` and their `_with` versions return a `Work`.
Stop it with `waggle.stop`, which waits for its cleanups, or wait for it
with `waggle.await`.

<!-- not compiled -->
```gleam
// 0.1 and 0.2
let pid = waggle.background(run, fn() { ask_the_model() })
process.kill(pid)
```

```gleam
// 0.3
let work = waggle.background(run, fn() { ask_the_model() })
waggle.stop(work)
```

`race` has no time limit of its own any more (0.1 gave each candidate 60 s,
0.2 the whole race). To keep one:

```gleam
waggle.race_with(
  run,
  [fn() { ask_the_model() }],
  fn(_) { True },
  waggle.options() |> waggle.timeout(60_000),
)
```

## Following a run

`waggle.subscribe` and `Step` are gone (0.1). `waggle.follow` returns the
state now and a subject that gets an `Applied` for each event after it, with
the event in its envelope. 0.2's `Applied(n:, event:, state:)` is now
`Applied(logged:, state:)`.

<!-- not compiled -->
```gleam
// 0.1
let steps = waggle.subscribe(run)
let assert Ok(waggle.Step(event:, state:)) = process.receive(steps, 1000)

// 0.2
let assert Ok(#(_n, _state, updates)) = waggle.follow(run, 1000)
let assert Ok(waggle.Applied(n:, event:, state:)) =
  process.receive(updates, 1000)
```

```gleam
// 0.3
let assert Ok(#(_n, _state, updates)) = waggle.follow(run, 1000)
let assert Ok(waggle.Applied(logged: waggle.Logged(n:, event:, ..), state:)) =
  process.receive(updates, 1000)
```

`hive.subscribe` sends the same updates, and `Current(n:, state:)` after a
crash, as in 0.2.

## Failure events (0.2)

`Ending` is gone. Each kind of work has its own failure type, so `on_failure`
handles only what can happen to it, and stopped work appends nothing:

- `background_with`: `BackgroundFailure`, which is `TimedOut` or
  `Crashed(reason)`;
- workers (new): `WorkerFailure`, which is `WorkerTimedOut`, `ReplyTimedOut`
  or `WorkerCrashed(reason)`;
- `race_with`: `RaceFailure`, which is `RaceTimedOut` or `NoneAccepted`;
- `gather_with`: `BranchFailure` for each branch, which is `BranchTimedOut`
  or `BranchCrashed(reason)`.

<!-- not compiled -->
```gleam
// 0.2
waggle.options()
|> waggle.on_failure(fn(ending) {
  case ending {
    waggle.Crashed(reason) -> ModelFailed(reason)
    _ -> ModelFailed("timed out")
  }
})
```

```gleam
// 0.3, for background_with
waggle.options()
|> waggle.on_failure(fn(failure) {
  case failure {
    waggle.TimedOut -> ModelFailed("timed out")
    waggle.Crashed(reason) -> ModelFailed(reason)
  }
})
```

## Internals that were public

`ask_snapshot`, `RunMsg`, `attach` and `detach` are gone, and `start_run`
takes other arguments. Use `snapshot`, `follow_into` and `unfollow`.
`waggle.id(run)` and `waggle.n(run)` are new.

## Changing codec

0.1 and 0.2 files read as they are with the default codec, `disk.terms()`,
as long as the event type hasn't changed. To move to JSON, or after you
change the event type, `disk.legacy` says how to read each old event. See
`disk.legacy` in the API docs.

## What to try next

Things that used to take your own code:

- [projections](projections.html) instead of a process that subscribed to
  every id and read the logs on start;
- [workers](workers.html) for work that takes messages and emits events, such
  as a chat that stays open;
- [`waggle/command`](running-commands.html) and
  [`waggle/process`](long-lived-programs.html) instead of your own port code;
- [`waggle/serve`](serving-lines.html) for a daemon on stdin and stdout.
