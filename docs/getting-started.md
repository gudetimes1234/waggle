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

waggle.append(run, Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"))
waggle.snapshot(run).a
// -> "NORTHBRIDGE SYS"
```

`append` writes the event to the log, then folds it into the state.
`snapshot` asks the run for its state.

## Calling a model

A model call is slow and can fail, so it runs in its own process.
`background` starts it there and appends its answer when it lands:

```gleam
waggle.background(run, fn() {
  ask_small("NORTHBRIDGE SYS", "North Bridge Systems Inc")
})
```

`ask_small` stands in for your model client, and it returns an `Event`. While
it works, the run keeps answering `snapshot`. If it crashes, only its own
process dies, and nothing is appended.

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

`gather` starts several calls and keeps every answer. A call that crashes
comes back as an event made by the second argument, and the third is appended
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
hive.get(matches, "r_2") == Ok(before)
// -> True
```

`hive.append` returns once the event is in the log and the state, and gives
back the state. If the run dies before it answers, the hive appends the event
to the run that replaced it, once. A run can die after writing an event and
before answering, so that retry can write the event twice: if an event must
count once, give it an id and skip repeats in `apply` ([Rules for
apply](rules-for-apply.html) shows how). `waggle.append_confirmed` does the
same for a run you hold; plain `waggle.append` doesn't wait, and an event sent
to a run that dies at that moment is lost.

If the supervisor gives up (100 restarts in 5 seconds by default; set it with
`hive.restart_tolerance`), the hive stops, and its calls return errors. The
process that started it carries on.

## Watching a run

`hive.subscribe` returns the state now and sends every step after it. It lasts
across crashes and idle stops, because the hive keeps it and hands it to each
new run for the id:

```gleam
let assert Ok(#(n, state, updates)) = hive.subscribe(matches, "r_2")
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
whose `n` you have already seen.

## Timeouts and cleanup

`background_with` and `race_with` take options. A model call that may hang gets
a timeout, an event to append when it fails, and a cleanup for anything it
started outside the BEAM:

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
    |> waggle.on_failure(fn(ending) { ModelFailed(string.inspect(ending)) }),
)
```

`waggle.cancel(run)` stops all of a run's work. Killing a process doesn't stop
a program it started, so give such work a cleanup.

## Keeping events in files

Memory logs are gone when the program stops. `waggle/disk` keeps one file per
id instead, synced on every write, so a new program picks up where the last
one stopped:

```gleam
let assert Ok(matches) = hive.new(disk.logs("runs"), init, apply) |> hive.start
```

## Where next

- [Rules for apply](rules-for-apply.html): what `apply` may and may not do.
- [Coming from LangGraph](coming-from-langgraph.html): each LangGraph feature
  and its waggle version.
