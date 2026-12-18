# Running commands

Agents call CLIs: `claude -p`, a linter, a test runner. `waggle/command` runs
one with its arguments, a working folder, stdin and a timeout, and gives back
its exit code, stdout and stderr. When the call has to stop early, the program
stops with it, along with every process it started.

```gleam
import waggle/command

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
```

## Arguments are a list

`new(program, args)` passes each argument to the program as it is. No shell
reads them, so a prompt full of quotes, `$`, `;` or backticks reaches the
program unchanged, and nothing in it can run as a command. A program name
without a `/` is looked up on `PATH`; one with a `/` is relative to `cwd`.

## stdin always ends

Many CLIs read stdin to its end before they start: `claude -p` with a prompt
on stdin is one. stdin is one of three things, and the program always sees
where it ends:

| `Stdin` | The program reads |
|---|---|
| `FromString(text)` | `text`, then the end |
| `FromFile(path)` | the file (`path` relative to `cwd`), then the end |
| `Closed` (the default) | nothing: the end at once |

There's no need for the `sh -c 'exec 0<file'` trick to give a program a file as
stdin. A `Closed` stdin is also never the VM's own stdin, so a program run by
a server from `waggle/serve` can't eat the server's input.

## What comes back

A program that ran to its end gives `Ok(Output(exit_code:, stdout:, stderr:))`,
whatever its exit code: a non-zero code is the program's answer, not a failure
to run it. A program killed by a signal exits with 128 plus the signal's
number.

stdout and stderr are kept apart. A program's JSON on stdout stays parseable
however much it warns on stderr, and the warnings are there to log when the
JSON doesn't come. (Merging them would lose that; leaving stderr on the VM's
own stderr would mix every program's warnings into the server's log with no
way to tell which call they came from.)

`Error` is one of:

| `CommandError` | When |
|---|---|
| `NotFound(program)` | no such program on `PATH`, or no file at that path |
| `NoSuchDirectory(path)` | `cwd` is not a directory |
| `CannotReadStdin(path)` | the `FromFile` path can't be read |
| `TimedOut(after:, stdout:, stderr:)` | killed after `timeout`; what it printed until then is kept |
| `CannotStart(reason)` | the OS refused to start it |

## Stopping it

A program is stopped together with every process it started, not only the
one `run` started: each is paused first, so it can't start another while its
children are looked up, and then the whole tree is killed. Then its process
group is killed too: every program an Erlang port starts leads a group of its
own, so a child whose parent has already exited (and so is no longer in the
tree) still goes. That happens:

- when `timeout` runs out;
- when the waggle work running the command (`background`, `race`, `gather`
  or a worker) is stopped, times out, or loses its race: `run` registers the kill with
  `waggle.defer_cleanup`, so it is done before the work's cleanups finish;
- when the process that called `run` dies for any other reason, such as a
  hive run restarted after a crash or a test killing it.

So inside work, leave `timeout` off and let the work's timeout cover the call:

```gleam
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
```

Two things this can't reach: a process that started a session of its own (a
daemon that detached itself), and children a program leaves behind after it
exits normally. A child that keeps the program's stdout open
also makes `run` wait until it exits, as a shell's `$(...)` would, so give
such programs a timeout.

`command.kill_tree(os_pid)` does the same tree kill for a process started some
other way.

## Temp folders

`command.temp_dir()` makes a fresh folder under `$TMPDIR` (or `/tmp`) that is
removed when the process that made it ends, or when the work that made it is
cancelled. Work runs in a process of its own, so a folder made inside work
lasts exactly as long as the work:

```gleam
waggle.background_with(run, fn() {
  let assert Ok(dir) = command.temp_dir()
  let assert Ok(Nil) = write_file(dir <> "/turn.txt", turn)
  let result =
    command.new("claude", ["-p"])
    |> command.cwd(dir)
    |> command.stdin(command.FromFile("turn.txt"))
    |> command.run
  JudgeAnswered(result)
}, options)
```

(`write_file` stands in for `simplifile.write` or whatever writes your
files.)

In a process that lives on, such as a server's main loop, use
`with_temp_dir`, which removes the folder as soon as the function returns or
crashes:

```gleam
use dir <- command.with_temp_dir()
// ...
```

## Platforms

Linux and macOS. The program runs through `/bin/sh` for one reason: an Erlang
port can't close a child's stdin without closing the whole port, so stdin and
stderr are pointed at files before the program starts. The shell line is
fixed; the stdin file, the stderr file, the program and its arguments arrive
as positional parameters, and `exec` replaces the shell with the program, so
its process id and exit code are the program's own. Children are found with
`ps -A -o pid= -o ppid=` and signalled with `kill`, both on every Linux and
macOS. Windows is not supported.
