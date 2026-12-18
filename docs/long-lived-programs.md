# Long-lived programs

`waggle/command` runs a program once and collects what it printed.
`waggle/process` is for a program that keeps running and talks in lines: a
model CLI kept open across the turns of a chat (`claude -p --input-format
stream-json`), a language server, a REPL.

```gleam
import waggle/process as child

let assert Ok(cat) = child.new("cat", []) |> child.start
child.send_line(cat, "hello")
assert child.receive(cat, 1000) == Ok(child.Line("hello"))
child.stop(cat)
```

The module is called `process`, like `gleam/erlang/process`, so import one of
them under another name.

## Starting

```gleam
child.new("claude", ["-p", "--input-format", "stream-json"])
|> child.cwd(dir)
|> child.env("CLAUDE_CONFIG_DIR", config)
|> child.stderr(child.ToFile("stderr.log"))
|> child.start
```

- A name without a `/` is looked up on `PATH`; a path with one is taken
  relative to `cwd`.
- Arguments are a list, passed to the program as they are. No shell reads
  them, so quotes, `;` and `$` are only characters.
- `env` adds a variable on top of this program's environment.
- stderr goes where this program's stderr goes (`Inherit`, the default), into
  stdout (`ToStdout`), to a file (`ToFile(path)`, appended, relative to
  `cwd`), or nowhere (`Discard`).

`start` returns `NotFound`, `NoSuchDirectory` or `CannotStart` when it can't.

## Talking to it

`send_line(child, line)` writes the line and a newline to the program's
stdin. It returns `False` once the program has exited or been stopped. Any
process can call it.

The process that called `start` owns the program and gets its messages:

- `Line(text)`: one whole line of stdout, without its line ending, however
  long. The port that reads stdout hands long lines over in pieces; they are
  joined before you see them. Bytes that aren't UTF-8 become U+FFFD.
- `Exited(status)`: the program exited, the last message it sends. A last
  line without a newline after it comes just before. A program killed by a
  signal exits with 128 + the signal's number.

Read them with `child.receive(child, timeout)`, or add them to a selector:

```gleam
let selector =
  process.new_selector()
  |> process.select_map(turns, Told)
  |> child.select(cli, Heard)
```

## Stopping it

`stop(child)` kills the program, every process under it, and every process
left in its process group, and returns once they are killed. It is safe to
call more than once, from any process, and after the program exited.

The group matters for programs that start their own children. Each program an
Erlang port starts leads a process group of its own. If the program exits
first, say because its stdin closed, its children are no longer under it, but
they are still in its group, and `stop` finds them there. A process that
starts a session of its own (a daemon that detached itself) is out of reach.

The same kill happens without `stop`:

- when the owner ends, for any reason, crash or kill included. The program is
  held by a small relay process that watches the owner, so its stdin stays
  open until the kill, and the program never sees an early end of input;
- when the owner is `background_with` or `start_worker` work that is
  stopped, times out or crashes: `start` registers `stop` with
  `waggle.defer_cleanup`, so the program is gone before the work's cleanups
  finish.

## A chat on waggle

A worker owns the program, takes turns from its inbox, writes each to the
program, and emits each reply as an event, so the run's log holds the whole
chat:

```gleam
type Event {
  Opened
  Said(String)
  Closed(status: Int)
}

type Turn {
  Turn(String)
  Bye
}

type Heard {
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

// One chat per question.
let assert Ok(run) = hive.wake(chats, question_id)
let chat =
  waggle.start_worker(run, chat, waggle.options() |> waggle.reply_timeout(45_000))
waggle.send(chat, Turn("How do I start?"))
```

If the run crashes, the chat carries on with the run that replaced it.
`hive.cancel(chats, question_id)` or `waggle.stop(waggle.work(chat))` ends it
and kills the program; so does a reply that takes over 45 seconds.

## Platforms

Linux and macOS. stderr to a file or nowhere goes through `/bin/sh` with a
fixed line: the file and the program with its arguments arrive as positional
parameters, and `exec` replaces the shell, so the process id and exit status
are the program's own. Processes are found with `ps` and signalled with
`kill`. Windows is not supported.
