//// The last sample of docs/serving-lines.md, run on the guide's first
//// sample (test/docs/serving_lines.gleam, started by test/my/server.gleam)
//// in a VM of its own.

import gleam/string
import waggle/command

pub fn serving_lines_guide_test() {
  let out = testing_a_server()
  assert string.contains(out.stderr, "handled 1 lines")
}

fn testing_a_server() -> command.Output {
  // The module with `main`, as Erlang names it: src/my/server.gleam is
  // "my@server".
  let my_server = "my@server"
  let assert Ok(out) =
    command.new("/bin/sh", [
      "-c",
      "exec erl -noshell -pa build/dev/erlang/*/ebin -eval '"
        <> my_server
        <> ":main()'",
    ])
    |> command.stdin(command.FromString("hello\nquit\n"))
    |> command.timeout(30_000)
    |> command.run
  assert out.exit_code == 0
  assert string.split(out.stdout, "\n")
    == ["{\"type\":\"ready\"}", "got hello", ""]
  out
}
