# Serving lines over stdin and stdout

A common shape for an agent daemon: another program (a TUI, an editor, a
script) starts it, writes requests to its stdin one line at a time, and reads
replies and updates from its stdout. `waggle/serve` is the loop around that:

```gleam
import gleam/int
import waggle/serve

pub fn main() {
  serve.new(0, fn(count, line) {
    case line {
      "quit" -> #(count, serve.Stop)
      _ -> {
        serve.write_line("got " <> line)
        #(count + 1, serve.Continue)
      }
    }
  })
  |> serve.ready("{\"type\":\"ready\"}")
  |> serve.on_stop(fn(count, _ending) {
    serve.log("handled " <> int.to_string(count) <> " lines")
    0
  })
  |> serve.run
}
```

Each line of stdin reaches the handler without its line ending (`\n` or
`\r\n`), in order, one at a time. The handler returns its new state and
`Continue` or `Stop`. What the lines mean is up to you: parse JSON in the
handler, or anything else.

## What `run` does

1. Sets stdin and stdout to UTF-8 text.
2. Moves OTP's logger to stderr (see below).
3. Writes the `ready` line, if you gave one, so the other side knows the
   server is up.
4. Calls `on_ready`, if you gave one. Lines it writes come after the ready
   line: replay work a previous run left unfinished here.
5. Starts a process that reads stdin. The handler never waits on input, and
   a slow handler never stops input from being read.
6. Gives each line to the handler until it returns `Stop` or stdin ends.
7. Calls `on_stop(state, ending)`, where `ending` is `Stopped` or
   `EndOfInput`, and halts the VM with the code it returns. Everything
   written before the halt is out first.

The end of stdin counts as a stop. The program that started the server may
quit, crash or just close the pipe, and the server then flushes and exits
instead of lingering as an orphan.

If the handler, `on_ready` or `on_stop` crashes, the crash goes to stderr and
the VM halts with 70, so the other side sees the server go rather than wait
on it forever.

## Writing replies

`serve.write_line(line)` writes one line to stdout. Any process may call it,
and lines from different processes never interleave, so a hive's
subscription or a background job can write updates while the handler is busy.

`serve.log(text)` writes to stderr, the place for the server's own log.

## Crash reports and stdout

A program started with `-noshell` (`gleam run`, an Erlang shipment) prints
OTP's reports on stdout: a crashed process, a supervisor restarting a child.
They come from OTP and land in the middle of the protocol. `run` moves the
logger's default handler to stderr, keeping its level and format, before
anything else happens.

If the program does work before `run` that could log, such as starting a
hive, call `serve.setup()` first; `run` calling it again is harmless. To give
up before `run`, log why and `serve.halt(code)`:

```gleam
pub fn main() {
  serve.setup()
  case start_daemon() {
    Error(why) -> {
      serve.log("couldn't start: " <> why)
      serve.halt(1)
    }
    Ok(daemon) ->
      serve.new(daemon, handle)
      |> serve.ready("{\"type\":\"ready\"}")
      |> serve.on_stop(fn(daemon, _ending) {
        // Write what is still owed before the VM halts.
        flush(daemon)
        0
      })
      |> serve.run
  }
}
```

## Testing a server

The handler is a plain function: test it by calling it. To test the whole
program, run it in a VM of its own with `waggle/command`, give it a script on
stdin, and compare its stdout line by line:

```gleam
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
```
