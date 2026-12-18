# Workers: work that takes messages

`background` runs one slow call and appends its answer. Some work lasts
longer and talks back and forth: a chat with a model CLI that stays open
across turns, a watcher that reports as it goes. `start_worker` is for that.
A worker:

- takes messages while it runs, on an inbox of its own;
- appends events as it goes with `emit`, before its final result;
- can be stopped on its own, without stopping the run's other work;
- keeps going when its run crashes, and carries on with the run that
  replaced it.

```gleam
import gleam/erlang/process
import waggle

type Turn {
  Turn(String)
  Bye
}

let chat =
  waggle.start_worker(
    run,
    fn(turns, emit) { chat_loop(turns, emit) },
    waggle.options()
      |> waggle.timeout(3_600_000)
      |> waggle.reply_timeout(45_000),
  )

waggle.send(chat, Turn("How do I start?"))
```

## The inbox

The work function gets `turns`, a `Subject` owned by the worker's own
process, and `emit`. Messages sent with `waggle.send(worker, msg)` (or
`process.send(waggle.inbox(worker), msg)`) arrive on it in the order they were
sent. Receive with `process.receive`, or put it in a `process.Selector` with
whatever else the worker waits for:

```gleam
fn chat_loop(turns, emit) -> Event {
  case process.receive_forever(turns) {
    Turn(text) -> {
      let reply = ask_the_model(text)
      let assert Ok(_) = emit(Replied(reply))
      chat_loop(turns, emit)
    }
    Bye -> ChatClosed
  }
}
```

A worker that has ended drops what is sent to it.

## Emitting events

`emit(event)` appends the event now and returns `Ok(state)` once it is in
the log and the state, like `append_confirmed`. It is how a worker records
each step: every reply in a chat, every file a scan found. The final result,
whatever the work function returns, is appended after the last emitted event.

Each emit has an id of its own and is retried under that id: on a
`waggle/hive` run that crashed, it goes to the run that replaced it and counts
once.

## Stopping one worker

`waggle.work(worker)` is the worker as `Work`, so the usual calls apply:

```gleam
// Wait until it is over by itself, for up to a second.
let finished = waggle.await(waggle.work(chat), 1000)

// Stop it, and wait until its cleanups have run.
waggle.stop(waggle.work(chat))
```

`stop` reaches exactly one worker. `waggle.cancel(run)` stops every piece of
work on a run, and `hive.cancel(hive, id)` every piece of work of an id.
Stopped work appends nothing more.

## When the run crashes

A worker is not tied to the run process that started it. If a hive run
crashes, the hive restarts it, and the worker keeps going: messages still
reach it, `emit` and its result go to the new run, and the new run counts the
worker as its own. So the new run doesn't stop for idleness while the worker
is busy, and `waggle.cancel` on it reaches the worker. The `Worker` value you
hold keeps working throughout.

## Timeouts

- `timeout(ms)` limits the worker's whole life.
- `reply_timeout(ms)` limits each answer: once a message is sent, the worker
  has `ms` to emit an event or finish. A worker waiting for its next message
  is never timed out by it. Messages sent while one is waiting don't restart
  the clock, and each emit stops it.

When either runs out, the worker is killed, its cleanups run, and the
`on_failure` event is appended. A worker's failure type is its own,
`WorkerFailure`: `WorkerTimedOut`, `ReplyTimedOut` or `WorkerCrashed`:

```gleam
waggle.options()
|> waggle.on_failure(fn(failure) {
  case failure {
    waggle.WorkerTimedOut -> ChatClosed
    waggle.ReplyTimedOut -> ChatFailed("no answer in 45 s")
    waggle.WorkerCrashed(reason) -> ChatFailed(reason)
  }
})
```

`on_failure` runs in the process that watches the worker, so it can also
write a status line or log before it returns the event. `on_cancel` runs
when the worker is stopped or timed out, for cleanup that doesn't depend on
how it ended.

## With a long-lived program

A worker and `waggle/process` fit together: the worker starts the program,
waits on its inbox and the program's output with one selector, and emits
each reply. Stopping the worker kills the program. See
[long-lived programs](long-lived-programs.html) for the full example.
