# todo_daemon

A small daemon built on [waggle](https://hexdocs.pm/waggle/): to-do lists
over JSON lines on stdin and stdout, the shape of a daemon that a TUI or an
editor starts and drives. It uses most of waggle in under 300 lines
(`src/todo_daemon.gleam`):

- **`waggle/hive`**: each list is a run, woken by its name. Its events
  (`Added`, `Done`, `Sorted`) are folded into the list by a pure `apply`.
- **`waggle/disk`**: each list's events go to a log file under `./data`,
  stored as JSON with `disk.logs_with(dir, disk.json(..))`. Stop the daemon,
  start it again, and every list is back.
- **`hive.project`**: a projection folds every event of every list into a
  summary and rewrites `./data/summary.json` after each one.
- **`waggle.start_worker`** and **`waggle/command`**: each list has a worker
  that sorts it on request by running `sort`, and emits the sorted order as
  an event.
- **`waggle/serve`**: the line loop, with a ready line, one request at a
  time, and a clean stop on `quit` or at the end of stdin.

## Run it

You need Gleam, Erlang/OTP 27 or later, and Linux or macOS (for `sort`).

```sh
cd examples/todo_daemon
gleam run
```

Then type requests, one per line:

```json
{"op":"add","list":"shop","item":"milk"}
{"op":"add","list":"shop","item":"eggs"}
{"op":"add","list":"shop","item":"bread"}
{"op":"done","list":"shop","item":"milk"}
{"op":"sort","list":"shop"}
{"op":"add","list":"work","item":"write report"}
{"op":"summary"}
{"op":"quit"}
```

The daemon answers each with one line:

```json
{"type":"ready"}
{"type":"list","list":"shop","open":["milk"],"done":0}
{"type":"list","list":"shop","open":["milk","eggs"],"done":0}
{"type":"list","list":"shop","open":["milk","eggs","bread"],"done":0}
{"type":"list","list":"shop","open":["eggs","bread"],"done":1}
{"type":"list","list":"shop","open":["bread","eggs"],"done":1}
{"type":"list","list":"work","open":["write report"],"done":0}
{"type":"summary","lists":{"shop":{"open":2,"done":1},"work":{"open":1,"done":0}}}
```

Run it again and ask for a list: it was read back from `./data`.

```sh
echo '{"op":"show","list":"shop"}' | gleam run
# {"type":"ready"}
# {"type":"list","list":"shop","open":["bread","eggs"],"done":1}
```

`cat data/summary.json` shows the summary the projection wrote. `gleam run`
prints its own `Compiling` and `Running` lines on stderr, so stdout holds
only the protocol.

## Requests

| Request | Reply |
|---|---|
| `{"op":"add","list":L,"item":I}` | the list, with `I` at the end |
| `{"op":"done","list":L,"item":I}` | the list, with `I` no longer open and `done` one more |
| `{"op":"show","list":L}` | the list |
| `{"op":"sort","list":L}` | the list, its open items sorted by `sort` |
| `{"op":"summary"}` | how many items are open and done in each list |
| `{"op":"quit"}` | none: the daemon stops (as it does at the end of stdin) |

Anything else gets `{"type":"error","message":...}`.

## Test

```sh
gleam test
```

`test/todo_daemon_test.gleam` runs the daemon in a VM of its own, in a fresh
folder, feeds it the session above, and checks every line it prints, then
starts it again on the same folder and checks the list came back.
