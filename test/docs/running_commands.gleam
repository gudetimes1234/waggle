//// The samples of docs/running-commands.md, compiled and partly run by
//// `gleam test`; docs_test checks each one is here.

import gleam/string
import waggle
import waggle/command

pub type Event {
  JudgeAnswered(Result(command.Output, command.CommandError))
  JudgeSkipped
}

pub fn first(dir, prompt) {
  let result =
    command.new("claude", ["-p", "--output-format", "json"])
    |> command.cwd(dir)
    |> command.stdin(command.FromString(prompt))
    |> command.timeout(60_000)
    |> command.run

  case result {
    Ok(command.Output(exit_code: 0, stdout:, ..)) -> parse(stdout)
    Ok(command.Output(stderr:, ..)) -> Error(stderr)
    Error(error) -> Error(command.describe_error(error))
  }
}

pub fn inside_work(run, prompt) {
  waggle.background_with(
    run,
    fn() {
      let result =
        command.new("claude", ["-p"])
        |> command.stdin(command.FromString(prompt))
        |> command.run
      JudgeAnswered(result)
    },
    waggle.options()
      |> waggle.timeout(60_000)
      |> waggle.on_failure(fn(_) { JudgeSkipped }),
  )
}

pub fn temp_folders(run, turn, options) {
  waggle.background_with(
    run,
    fn() {
      let assert Ok(dir) = command.temp_dir()
      let assert Ok(Nil) = write_file(dir <> "/turn.txt", turn)
      let result =
        command.new("claude", ["-p"])
        |> command.cwd(dir)
        |> command.stdin(command.FromFile("turn.txt"))
        |> command.run
      JudgeAnswered(result)
    },
    options,
  )
}

pub fn with_temp_dir() {
  use dir <- command.with_temp_dir()
  // ...
  string.length(dir)
}

// ---------------------------------------------------------------- stand-ins

fn parse(stdout: String) -> Result(String, String) {
  Ok(stdout)
}

fn write_file(_path: String, _text: String) -> Result(Nil, Nil) {
  Ok(Nil)
}
