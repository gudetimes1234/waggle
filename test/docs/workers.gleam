//// The samples of docs/workers.md, compiled and run by `gleam test`;
//// docs_test checks each one is here.

import gleam/erlang/process
import waggle
import waggle/testing

type Turn {
  Turn(String)
  Bye
}

pub type Event {
  Replied(String)
  ChatClosed
  ChatFailed(String)
}

fn apply(replies: List(Event), event: Event) -> List(Event) {
  [event, ..replies]
}

pub fn workers_guide_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, [], apply)

  let chat =
    waggle.start_worker(
      run,
      fn(turns, emit) { chat_loop(turns, emit) },
      waggle.options()
        |> waggle.timeout(3_600_000)
        |> waggle.reply_timeout(45_000),
    )

  waggle.send(chat, Turn("How do I start?"))
  assert testing.eventually(within: 1000, check: fn() {
    waggle.snapshot(run) == Ok([Replied("You asked: How do I start?")])
  })

  waggle.send(chat, Bye)
  // Wait until it is over by itself, for up to a second.
  let finished = waggle.await(waggle.work(chat), 1000)

  // Stop it, and wait until its cleanups have run.
  waggle.stop(waggle.work(chat))
  assert finished == Ok(Nil)
  assert waggle.snapshot(run)
    == Ok([ChatClosed, Replied("You asked: How do I start?")])
}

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

pub fn timeouts() {
  waggle.options()
  |> waggle.on_failure(fn(failure) {
    case failure {
      waggle.WorkerTimedOut -> ChatClosed
      waggle.ReplyTimedOut -> ChatFailed("no answer in 45 s")
      waggle.WorkerCrashed(reason) -> ChatFailed(reason)
    }
  })
}

// ---------------------------------------------------------------- stand-ins

fn ask_the_model(text: String) -> String {
  "You asked: " <> text
}
