# Rules for apply

`apply(state, event) -> state` is the only place a run's state changes. waggle
calls it in two situations: when an event arrives, and when a run replays its
log after a crash, a restart or an idle stop. Both have to give the same
state, and these rules make sure they do.

## Keep it pure

`apply` may not read the clock, make random numbers, read files, call a
database or call a model. Each of those can give a different answer on replay,
and the replayed run would then disagree with the one that crashed.

Anything `apply` needs from outside goes in the event instead:

<!-- not compiled -->
```gleam
// Wrong: the clock is read during apply, so replay gets a different time.
PersonDecided(same:) -> Match(..state, decided: Ok(same), decided_at: now())

// Right: the time was read when the event was made, and is part of it.
PersonDecided(same:, at:) -> Match(..state, decided: Ok(same), decided_at: at)
```

The time an event was written is already kept: every event's envelope has
`at`, stamped by the run when it writes the event and read back from the log on
replay. Start the run with `waggle.start_logged` (or `hive.new_logged`), and
`apply` gets the whole envelope:

```gleam
pub fn apply(state: Match, logged: waggle.Logged(Event)) -> Match {
  case logged.event {
    PersonDecided(same:) ->
      Match(..state, decided: Ok(same), decided_at: logged.at)
    _ -> state
  }
}
```

## Model calls go outside

A model call is the most common thing that doesn't belong in `apply`. Make it
with `background`, `race` or `gather`. Each runs the call in its own process
and appends the answer as an event. Once the answer is in the log, a replay
reads it from there, so a crash never costs a second call and never gets a
different answer.

```gleam
waggle.background(run, fn() {
  let #(same, p) = ask_the_model(a, b)
  ModelSaid(model: "small", same:, p:)
})
```

## Repeated events are dropped for you

Some sources deliver an event more than once, such as Kafka after a consumer
restarts, or a client that resends an event it never heard back about. waggle's
own retries do too: `hive.append` tries again when the run dies before it
answers.

Every event has an id, and a run drops an id it already has before writing
it, so `apply` never sees a repeat. The ids come back from the log when a run
starts, so this holds across crashes and restarts. When an event arrives with
an id of its own, pass it on, and a repeat from the source is dropped too:

```gleam
hive.append_with(
  matches,
  "r_2",
  event,
  event_id: message.id,
  retries: 10,
  timeout: 2000,
)
```

`apply` no longer needs a `seen` set. (A log written by waggle 0.1 or 0.2
can hold an event twice; give those events their ids with `disk.legacy`, and
the replay drops the repeat.)

## Don't crash on events you didn't expect

If `apply` crashes on an event, the run crashes, and the replay after the
restart reaches the same event and crashes again. After too many restarts the
hive's supervisor gives up. Gleam's compiler already makes `apply` handle
every kind of event, so the crashes left are the ones you write: `let assert`,
`panic`, or a division by zero. Keep those out of `apply`, and check model
output before it becomes an event.

## Changing the event type

`disk.logs` stores events as Erlang terms. Read it back with the same event
type that wrote it. Adding a constructor is safe. Renaming or removing one, or
changing its fields, leaves old entries that the new code can't read.

For an event type that will change, give the log a codec that you control,
such as JSON:

```gleam
disk.logs_with("runs", disk.json(event_to_json, event_decoder()))
```

Then a new field gets a default in the decoder (`decode.optional_field`), and
a variant you remove stops decoding. An entry the decoder can't read is
skipped (`disk.Skip`, the default): the run starts without it, its id still
counts as seen, and `waggle.read_contents` lists it with the reason. Set
`disk.on_unknown(codec, disk.Fail)` to refuse to start instead.
