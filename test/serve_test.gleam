//// waggle/serve, end to end: serve_child runs in a VM of its own, its
//// stdin is a script, and its stdout must be exactly the protocol.

import gleam/int
import gleam/list
import gleam/string
import waggle/command

/// serve_child in a fresh VM, fed `script` on stdin until its end.
fn session(script: String) -> command.Output {
  let assert Ok(out) =
    command.new("/bin/sh", [
      "-c",
      "exec erl -noshell -pa build/dev/erlang/*/ebin -eval 'serve_child:main()'",
    ])
    |> command.stdin(command.FromString(script))
    |> command.timeout(30_000)
    |> command.run
  out
}

fn lines(text: String) -> List(String) {
  string.split(text, "\n") |> list.filter(fn(line) { line != "" })
}

// Lines in, lines out, in order; replies are UTF-8 and CRLF endings are
// dropped; a crash report from another process goes to stderr; `Stop` calls
// on_stop and halts with its code; lines after it are never read.
pub fn scripted_session_test() {
  let out =
    session("echo héllo ✓\r\necho two\ncrash-elsewhere\nquit\necho never\n")
  assert out.exit_code == 3
  assert lines(out.stdout)
    == ["ready", "after ready", "héllo ✓", "two", "stopping 3 stopped"]
  assert string.contains(out.stderr, "boom-elsewhere")
}

// The end of stdin stops the server like `Stop`, and everything on_stop
// writes is out before the VM halts.
pub fn end_of_input_flushes_test() {
  let out = session("echo a\necho b\n")
  assert out.exit_code == 0
  let flushed =
    int.range(from: 2000, to: 0, with: [], run: fn(acc, n) {
      ["flush " <> int.to_string(n), ..acc]
    })
  assert lines(out.stdout)
    == ["ready", "after ready", "a", "b", "stopping 2 end_of_input", ..flushed]
}

// A server with nothing on stdin starts, sees the end and stops.
pub fn empty_input_test() {
  let out = session("")
  assert out.exit_code == 0
  assert list.take(lines(out.stdout), 3)
    == ["ready", "after ready", "stopping 0 end_of_input"]
}

// A handler that crashes halts the VM with 70 and says why on stderr,
// instead of leaving the other side waiting.
pub fn handler_crash_halts_test() {
  let out = session("echo one\nboom\necho never\n")
  assert out.exit_code == 70
  assert lines(out.stdout) == ["ready", "after ready", "one"]
  assert string.contains(out.stderr, "serve: crashed")
  assert string.contains(out.stderr, "boom-in-handler")
}
