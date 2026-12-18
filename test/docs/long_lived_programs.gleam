//// The samples of docs/long-lived-programs.md, compiled by `gleam test`;
//// docs_test checks each one is here.

import gleam/erlang/process
import waggle
import waggle/hive
import waggle/process as child

pub fn long_lived_programs_guide_test() {
  let assert Ok(cat) = child.new("cat", []) |> child.start
  child.send_line(cat, "hello")
  assert child.receive(cat, 1000) == Ok(child.Line("hello"))
  child.stop(cat)
}

pub fn starting(dir, config) {
  child.new("claude", ["-p", "--input-format", "stream-json"])
  |> child.cwd(dir)
  |> child.env("CLAUDE_CONFIG_DIR", config)
  |> child.stderr(child.ToFile("stderr.log"))
  |> child.start
}

pub type Event {
  Opened
  Said(String)
  Closed(status: Int)
}

pub type Turn {
  Turn(String)
  Bye
}

pub type Heard {
  Told(Turn)
  Heard(child.Message)
}

fn chat(turns, emit) -> Event {
  let assert Ok(cli) = child.new("my-model-cli", []) |> child.start
  let assert Ok(_) = emit(Opened)
  let selector =
    process.new_selector()
    |> process.select_map(turns, Told)
    |> child.select(cli, Heard)
  chat_loop(cli, selector, emit)
}

fn chat_loop(cli, selector, emit) -> Event {
  case process.selector_receive_forever(selector) {
    Told(Turn(text)) -> {
      child.send_line(cli, text)
      chat_loop(cli, selector, emit)
    }
    Told(Bye) -> {
      child.stop(cli)
      Closed(-1)
    }
    Heard(child.Line(reply)) -> {
      let assert Ok(_) = emit(Said(reply))
      chat_loop(cli, selector, emit)
    }
    Heard(child.Exited(status)) -> Closed(status)
  }
}

pub fn a_chat_on_waggle(
  chats: hive.Hive(String, List(Event), Event),
  question_id,
) {
  // One chat per question.
  let assert Ok(run) = hive.wake(chats, question_id)
  let chat =
    waggle.start_worker(
      run,
      chat,
      waggle.options() |> waggle.reply_timeout(45_000),
    )
  waggle.send(chat, Turn("How do I start?"))
}
