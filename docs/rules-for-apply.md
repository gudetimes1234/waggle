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

```gleam
// Wrong: the clock is read during apply, so replay gets a different time.
ModelSaid(answer) -> Match(..state, answer:, at: now())

// Right: the time was read when the event was made, and is part of it.
ModelSaid(answer:, at:) -> Match(..state, answer:, at:)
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

## Skip events you've already seen

Some sources deliver an event more than once, such as Kafka after a consumer
restarts. waggle itself can too: `hive.append` and `append_confirmed` retry
once when the run dies before it answers, and a run that died after writing
the event leaves it in the log, so the retry writes it again. Results from
`background`, `race` and `gather` go through the same path. waggle doesn't
drop repeats for you. Give each event an id, keep the ids you've folded in the
state, and skip repeats:

```gleam
pub fn apply(state: Match, event: Event) -> Match {
  case set.contains(state.seen, event.id) {
    True -> state
    False -> {
      let state = Match(..state, seen: set.insert(state.seen, event.id))
      // ... handle the event
      state
    }
  }
}
```

## Don't crash on events you didn't expect

If `apply` crashes on an event, the run crashes, and the replay after the
restart reaches the same event and crashes again. After too many restarts the
hive's supervisor gives up. Gleam's compiler already makes `apply` handle
every kind of event, so the crashes left are the ones you write: `let assert`,
`panic`, or a division by zero. Keep those out of `apply`, and check model
output before it becomes an event.

## Changing the event type

A `waggle/disk` file stores events as Erlang terms. Read it back with the
same event type that wrote it. Adding a constructor is safe. Renaming or
removing one, or changing its fields, leaves old files that the new code can't
fold.
