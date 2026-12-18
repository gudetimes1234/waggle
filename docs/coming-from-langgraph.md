# Coming from LangGraph

waggle covers the same ground as LangGraph's runtime: state, threads,
checkpoints, time travel, streaming, fan-out and people in the loop. It builds
them from BEAM processes and an OTP supervisor instead of a graph engine. This
page takes LangGraph's features one at a time and shows the waggle version.

The big difference sits under all of them. LangGraph saves snapshots of the
state, and a node can do anything, model calls included. waggle saves events,
and the state is whatever folding them through a pure `apply` gives back.
Model calls happen outside `apply`, and their answers come back as events.

| LangGraph | waggle |
|---|---|
| State and reducers | `init(id)` and `apply(state, event) -> state` |
| Threads (`thread_id`) | `waggle/hive`, one run per id |
| Durable execution | the hive's supervisor restarts a crashed run, which replays its log |
| Checkpointers | `waggle/disk`, with a codec of your choice, or any `Log` you write |
| Time travel, forking | `state_at`, `history`, `fork`, `steps` |
| Streaming | `follow`, `hive.subscribe` |
| Custom stream data from a node (`get_stream_writer`) | `emit` from a worker |
| A cross-thread view kept in sync by hand (`Store`, a database) | `hive.project` |
| A node that keeps a conversation going | `start_worker`, with `waggle/process` for a CLI |
| `Send` (map-reduce) | `gather` |
| Interrupts | `append` a person's decision |
| (none built in) | `race` |
| (none built in) | event ids: a repeated event is dropped, so appends are safe to retry |
| Cancelling a run | `waggle.stop(work)`, `hive.cancel`, `hive.stop` |
| Tools that shell out | `waggle/command` (once), `waggle/process` (kept open) |
| Graph builder | not built: routing is a function you write |

## State and reducers

LangGraph's state is a typed dict, and each node returns the keys it changes:

```python
class Match(TypedDict):
    a: str
    b: str
    p: NotRequired[float]

def ask_jev(state: Match):
    same, p = jev_ask(state["a"], state["b"])
    return {"same_entity": same, "p": p}
```

In waggle the state is a type of your own and every change is an event, folded
in by `apply`:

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

## Threads

LangGraph keys a conversation by `thread_id` in the config:

```python
config = {"configurable": {"thread_id": "r_2"}}
graph.invoke({"a": "NORTHBRIDGE SYS", "b": "North Bridge Systems Inc"}, config)
```

waggle keys a run by its id in a hive. The run is a process: it starts when its
id is first woken and stops after a minute with nothing to do.

```gleam
let assert Ok(matches) = hive.new(logs, init, apply) |> hive.start
let assert Ok(_state) =
  hive.append(matches, "r_2", Asked("NORTHBRIDGE SYS", "North Bridge Systems Inc"))
```

## Durable execution

LangGraph recovers a thread by loading its last checkpoint and running the
nodes after it again. Those nodes may call a model, so a recovered run can come
out different.

In waggle, a run that crashes is restarted by the hive's supervisor and folds
its log back into state. The model's answers are already in the log, so the
replay never calls a model and always lands on the same state. Other runs are
separate processes and aren't touched.

## Checkpointers

```python
with SqliteSaver.from_conn_string("runs.db") as checkpointer:
    graph = builder.compile(checkpointer=checkpointer)
```

```gleam
// One file per id under ./runs, synced on every write.
hive.new(disk.logs("runs"), init, apply)
```

Each event is kept in an envelope: its id, the time it was written and its
place in the log (`waggle.Logged`). `disk.logs` stores the events as Erlang
terms; `disk.logs_with(dir, disk.json(encode, decoder))` stores them as JSON,
so the event type can change and old entries it no longer knows are skipped.

A `Log` is two functions, `read` and `write` (`waggle.new_log`), so a log in
Postgres or Kafka is one more pair of them. waggle doesn't ship those yet.

## Time travel and forking

LangGraph lists past checkpoints and forks from one with `update_state`:

```python
history = list(graph.get_state_history(config))
fork_config = graph.update_state(history[2].config, {"p": 0.9})
graph.invoke(None, fork_config)
```

waggle works the past states out from the events:

```gleam
// The state after event 2, and the state before any event and after each.
let assert Ok(after_two) = waggle.state_at(log, init("r_2"), apply, 2)
let assert Ok(states) = waggle.history(log, init("r_2"), apply)

// Each event with the state after it, from any list of events.
let assert Ok(events) = hive.events(matches, "r_2")
let steps = waggle.steps(events, init("r_2"), apply)

// Copy the first 2 events into a new log, and carry on from there.
let assert Ok(other) = waggle.start_log()
let assert Ok(Nil) = waggle.fork(log, 2, other)
let assert Ok(retry) = waggle.start(other, init("r_2"), apply)
```

The same fold with a different `apply` replays real history under new rules:
`waggle.fold(events, init("r_2"), apply_with_new_numbers)`.

## Streaming

```python
for update in graph.stream(inputs, config, stream_mode="updates"):
    print(update)
```

```gleam
// The state after event n, then Applied(logged:, state:) for each event
// after it, in order; logged.n is its place in the log.
let assert Ok(#(n, state, updates)) = hive.subscribe(matches, "r_2")
let next = process.receive(updates, 5000)
```

The hive keeps the subscription, so it carries on when the run crashes and
restarts or stops for idleness and is woken again. After a crash, the new run
sends `Current(n:, state:)` first. `waggle.follow` does the same for one run,
without the hive.

A node in LangGraph can stream data of its own while it runs
(`get_stream_writer`). A waggle worker does that with `emit`: each emitted
event is in the log and reaches subscribers before the worker's final
result.

## Views across threads

LangGraph's state is per thread; a view over every thread (a dashboard, an
index) is something you keep in sync yourself, in a `Store` or a database,
from inside the nodes. In waggle every change is already an event, so a
projection folds them all into one value of your own:

```gleam
let assert Ok(totals) =
  hive.project(
    matches,
    ids: fn() { disk.ids("runs") },
    init: dict.new(),
    handle: fn(totals, id, _logged, state) { dict.insert(totals, id, state) },
  )
```

It reads every log on start, then follows every run, with no gaps or repeats
across crashes. See [projections](projections.html).

## Send (map-reduce)

LangGraph fans out with `Send` from a conditional edge, and a reducer collects
the results:

```python
def fan_out(state):
    return [Send("ask", {"model": m}) for m in ["small", "big"]]
```

waggle's `gather` runs each branch in its own process and appends each answer
as it lands. A branch that crashes becomes an event too, so one bad call never
leaves the run waiting:

```gleam
waggle.gather(
  run,
  [fn() { ask_small(a, b) }, fn() { ask_big(a, b) }],
  ModelFailed,
  AllAnswered,
)
```

## Interrupts

LangGraph pauses a node with `interrupt` and resumes it with
`Command(resume=...)`. In waggle a person's decision is an event like any
other, and it can arrive while a model call is still running:

```gleam
waggle.append(run, PersonDecided(False))
```

## Conversations

A LangGraph node runs once per step. A chat with a model that stays open
across turns doesn't fit a step, so it lives outside the graph. In waggle it
is a worker: work with an inbox, which emits each reply as an event and lasts
as long as the conversation. Paired with `waggle/process`, it keeps a model
CLI open and kills it, with everything it started, when the chat is closed or
times out:

```gleam
let chat = waggle.start_worker(run, chat_loop, waggle.options())
waggle.send(chat, Turn("How do I start?"))
```

See [workers](workers.html) and [long-lived programs](long-lived-programs.html).

## race: nothing like it in LangGraph

`race` starts several calls and keeps the first answer that passes a check,
killing the rest. Use it to ask a small model and a big one and take whichever
is sure first. `race_with` adds a timeout, and cleanups that run for the
candidates it kills, such as stopping a CLI the candidate started.

## What waggle doesn't have

- **A graph builder.** There are no nodes or edges. What happens next is a
  plain function of the state, which you call wherever you decide what to do.
- **Postgres and Kafka logs.** Memory and files only, so far.
- **Subgraphs, a visual editor, or the LangGraph platform.** waggle is a
  library and nothing else.
