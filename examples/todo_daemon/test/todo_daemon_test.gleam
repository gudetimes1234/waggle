//// The daemon end to end: it runs in a VM of its own, in a fresh folder,
//// with a script on stdin, and its stdout must be exactly the replies. A
//// second VM on the same folder finds the lists where the first left them.

import gleam/string
import gleeunit
import simplifile
import waggle/command
import waggle/testing

pub fn main() -> Nil {
  gleeunit.main()
}

/// The daemon in a fresh VM whose working folder is `dir`, fed `script` on
/// stdin until its end.
fn session(dir: String, script: List(String)) -> command.Output {
  let assert Ok(out) =
    command.new("/bin/sh", [
      "-c",
      "root=$PWD; cd \"$1\" && exec erl -noshell"
        <> " -pa \"$root\"/build/dev/erlang/*/ebin"
        <> " -eval 'todo_daemon:main()'",
      "sh",
      dir,
    ])
    |> command.stdin(command.FromString(string.join(script, "\n") <> "\n"))
    |> command.timeout(30_000)
    |> command.run
  out
}

pub fn scripted_session_test() {
  let dir = testing.temp_dir("todo")
  let out =
    session(dir, [
      "{\"op\":\"add\",\"list\":\"shop\",\"item\":\"milk\"}",
      "{\"op\":\"add\",\"list\":\"shop\",\"item\":\"eggs\"}",
      "{\"op\":\"add\",\"list\":\"shop\",\"item\":\"bread\"}",
      "{\"op\":\"done\",\"list\":\"shop\",\"item\":\"milk\"}",
      "{\"op\":\"sort\",\"list\":\"shop\"}",
      "{\"op\":\"add\",\"list\":\"work\",\"item\":\"write report\"}",
      "{\"op\":\"summary\"}",
      "hello",
      "{\"op\":\"quit\"}",
      "{\"op\":\"add\",\"list\":\"shop\",\"item\":\"never read\"}",
    ])
  assert out.exit_code == 0
  assert string.split(out.stdout, "\n")
    == [
      "{\"type\":\"ready\"}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"milk\"],\"done\":0}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"milk\",\"eggs\"],\"done\":0}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"milk\",\"eggs\",\"bread\"],\"done\":0}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"eggs\",\"bread\"],\"done\":1}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"bread\",\"eggs\"],\"done\":1}",
      "{\"type\":\"list\",\"list\":\"work\",\"open\":[\"write report\"],\"done\":0}",
      "{\"type\":\"summary\",\"lists\":{\"shop\":{\"open\":2,\"done\":1},\"work\":{\"open\":1,\"done\":0}}}",
      "{\"type\":\"error\",\"message\":\"not a request: hello\"}",
      "",
    ]
  assert simplifile.read(dir <> "/data/summary.json")
    == Ok(
      "{\"type\":\"summary\",\"lists\":{\"shop\":{\"open\":2,\"done\":1},\"work\":{\"open\":1,\"done\":0}}}",
    )

  // A new VM replays the logs: the sorted list is still sorted. The end of
  // stdin stops it like `quit`.
  let out = session(dir, ["{\"op\":\"show\",\"list\":\"shop\"}"])
  assert out.exit_code == 0
  assert string.split(out.stdout, "\n")
    == [
      "{\"type\":\"ready\"}",
      "{\"type\":\"list\",\"list\":\"shop\",\"open\":[\"bread\",\"eggs\"],\"done\":1}",
      "",
    ]
}
