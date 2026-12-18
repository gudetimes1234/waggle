# Getting started

This guide builds one agent run step by step: a run that asks models whether
two company names belong to the same company. By the end it calls two models
at once, survives a crash, and keeps its events in a file.

```sh
gleam add waggle
```

## Events and state

A run's state changes only through events. Start by writing down everything
that can happen to the run, as a type:

```gleam
pub type Event {
  Asked(a: String, b: String)
  ModelSaid(model: String, same: Bool, p: Float)
  ModelFailed(reason: String)
  AllAnswered
  PersonDecided(same: Bool)
}
```

Then the state, and where it starts. `init` takes the run's id, which matters
once there are many runs (see "Many runs" below):

```gleam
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
```

`apply` folds one event into the state. It has to be pure: no clock, no
randomness, no I/O, and no model calls. [Rules for apply](rules-for-apply.html)
says why.

```gleam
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
```

## A first run

A run needs a log to keep its events in. `start_log` keeps one in memory:

```gleam
let assert Ok(log) = waggle.start_log()
let assert Ok(run) = waggle.start(log, init("r_2"), apply)

let assert Ok(state) =
  waggle.append_confirmed(
    run,
    Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"),
    5000,
  )
assert state.a == "NORTHBRIDGE SYS"
```

`append_confirmed` writes the event to the log, then folds it into the state,
and returns the state after it. `waggle.snapshot(run)` asks the run for its
state at any time.

The log keeps each event in an envelope, `waggle.Logged(id, at, n, event)`:
an id of its own, the time the run wrote it, and its place in the log. `apply`
only sees the event. If the state needs the time, start the run with
`waggle.start_logged`, whose `apply` gets the whole envelope; the time comes
from the log on replay, so `apply` stays pure.

## Calling a model

A model call is slow and can fail, so it runs in its own process.
`background` starts it there and appends its answer when it lands:

```gleam
let work =
  waggle.background(run, fn() {
    ask_small("NORTHBRIDGE SYS", "North Bridge Systems Inc")
  })

// Wait until it is over: its answer is in the state by then.
let assert Ok(Nil) = waggle.await(work, 5000)
```

`ask_small` stands in for your model client, and it returns an `Event`. While
it works, the run keeps answering `snapshot`. If it crashes, only its own
process dies, and nothing is appended.

`background` returns a `Work`: `waggle.await(work, timeout)` waits until it
is over, `waggle.is_running(work)` says whether it still is, and
`waggle.stop(work)` stops it and waits for its cleanups.

## Two models at once

`race` starts several calls and keeps the first answer that passes a check.
The others are killed:

```gleam
let a = "NORTHBRIDGE SYS"
let b = "North Bridge Systems Inc"

waggle.race(run, [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }], fn(event) {
  case event {
    ModelSaid(p:, ..) -> p >=. 0.8
    _ -> False
  }
})
```

`race` waits as long as its candidates take; `race_with` takes a timeout (see
"Timeouts and cleanup" below).

`gather` starts several calls and keeps every answer. A call that crashes
comes back as an event made by the third argument, and the fourth is appended
once every call is in:

```gleam
waggle.gather(
  run,
  [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }],
  ModelFailed,
  AllAnswered,
)
```

## A person in the loop

A person's decision is one more event. It can arrive at any time, even while
a model call is still running:

```gleam
waggle.append(run, PersonDecided(False))
```

## Many runs

Real programs have many runs, one per thing being worked on. `waggle/hive`
keeps one run per id. It starts a run the first time its id is woken, and stops
it after a minute with nothing to do. The runs live under an OTP supervisor,
so a run that crashes is started again and replays its log:

```gleam
let assert Ok(logs) = waggle.start_logs()
let assert Ok(matches) = hive.new(logs, init, apply) |> hive.start

let assert Ok(_) =
  hive.append(matches, "r_2", Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"))
let assert Ok(before) = hive.append(matches, "r_2", PersonDecided(False))
let assert Ok(run) = hive.wake(matches, "r_2")

process.kill(waggle.pid(run))

// The supervisor has started r_2 again, and it replayed its log.
assert hive.get(matches, "r_2") == Ok(before)
```

`hive.append` returns once the event is in the log and the state, and gives
back the state. If the run dies before it answers, or doesn't answer in time,
the hive tries again on the run that replaced it (3 more times unless set with
`hive.append_retries`). Every try carries the same event id, and a run drops
an id it already has, so the event counts once however many tries it takes.

When the event comes from outside with an id of its own (a client that may
resend it, a queue that may deliver it twice), pass that id, and a repeat is
dropped even across restarts of the program:

```gleam
hive.append_with_id(matches, "r_2", PersonDecided(False), event_id: request.id)
```

`hive.append_with` also takes your own retries and timeout for each try, and
`waggle.append_with_id` does the same for a run you hold. Plain
`waggle.append` doesn't wait, and an event sent to a run that dies at that
moment is lost.

If the supervisor gives up (100 restarts in 5 seconds by default; set it with
`hive.restart_tolerance`), the hive stops, and its calls return
`HiveStopped`. The process that started it carries on. `hive.stop` stops it
on purpose, after stopping its work.

## Watching a run

`hive.subscribe` returns the state now and sends every step after it. It lasts
across crashes and idle stops, because the hive keeps it and hands it to each
new run for the id:

```gleam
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
```

`n` counts events since the log began and never goes back, so skip an update
whose `n` you have already seen. `Applied` carries the event in its envelope:
`Applied(logged:, state:)`, with `logged.n`, `logged.id` and `logged.at`.

To read a run's events without waking it, use `hive.events(matches, "r_2")`,
and fold them with `waggle.fold` or `waggle.steps`, the same way the run does.

## Timeouts and cleanup

`background_with`, `race_with` and `gather_with` take options. A model call
that may hang gets a timeout, an event to append when it fails, and a cleanup
for anything it started outside the BEAM:

```gleam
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
        waggle.TimedOut -> ModelFailed("timed out")
        waggle.Crashed(reason) -> ModelFailed(reason)
      }
    }),
)
```

Each kind has its own failure type, so `on_failure` handles only what can
happen to it: `BackgroundFailure` (`TimedOut`, `Crashed`), `RaceFailure`
(`RaceTimedOut`, `NoneAccepted`), for each branch of a gather
`BranchFailure` (`BranchTimedOut`, `BranchCrashed`), and for a
[worker](workers.html) `WorkerFailure` (`WorkerTimedOut`, `ReplyTimedOut`,
`WorkerCrashed`).

`waggle.cancel(run)` stops all of a run's work, and `hive.cancel(matches,
"r_2")` stops all work for an id, including work started by a run of it that
has since crashed, and waits for the cleanups. Killing a process doesn't stop
a program it started, so give such work a cleanup.

## Keeping events in files

Memory logs are gone when the program stops. `waggle/disk` keeps one file per
id instead, synced on every write, so a new program picks up where the last
one stopped:

```gleam
let assert Ok(matches) = hive.new(disk.logs("runs"), init, apply) |> hive.start
```

`disk.logs` stores events as Erlang terms, which read back only with the
event type that wrote them. To let the type change over time, store them as
JSON with your own encoder and decoder; an entry the decoder no longer knows
is skipped instead of crashing the run:

```gleam
let codec = disk.json(event_to_json, event_decoder())
let assert Ok(matches) =
  hive.new(disk.logs_with("runs", codec), init, apply) |> hive.start
```

`disk.ids("runs")` lists the ids with a log, and `disk.path("runs", id)` gives
the file for one.

## Where next

- [Rules for apply](rules-for-apply.html): what `apply` may and may not do.
- [Projections](projections.html): one value, such as an index or a table of
  totals, kept up to date from every run in a hive.
- [Workers](workers.html): work that takes messages and emits events as it
  goes, such as a chat that stays open across turns.
- [Running commands](running-commands.html) and
  [long-lived programs](long-lived-programs.html): CLIs run once or kept open.
- [Serving lines over stdin and stdout](serving-lines.html): the daemon
  around it all.
- [Coming from LangGraph](coming-from-langgraph.html): each LangGraph feature
  and its waggle version.

The [`examples/todo_daemon`](https://tangled.org/gudetimes.tngl.sh/waggle/blob/v0.3.0/examples/todo_daemon/README.md) folder of the source repository puts
most of these together in one small daemon you can run and drive by hand.
