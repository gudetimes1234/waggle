# Projections

A run's state answers questions about one id. Some questions span every id:
a table of totals, an index file with one row per id, a search index. A
projection keeps one value of your own up to date from the events of every
run in a hive.

```gleam
import gleam/dict
import waggle/disk
import waggle/hive

// One log file per id under `dir`; each event adds to the total.
let assert Ok(bees) =
  hive.new(disk.logs(dir), fn(_id) { 0 }, fn(total, n) { total + n })
  |> hive.start

let assert Ok(totals) =
  hive.project(
    bees,
    ids: fn() { disk.ids(dir) },
    init: dict.new(),
    handle: fn(totals, id, _logged, state) { dict.insert(totals, id, state) },
  )
```

`handle` gets four things: the value so far, the id, the event in its envelope
(`waggle.Logged`, with its `id`, `at` and `n`) and the run's state after the
event. It returns the new value.

## What it sees

On start, the projection reads the log of every id `ids` returns, without
waking any run, and calls `handle` for each event, oldest first. Then it
follows every run of the hive: the ones awake now and every one woken later,
new ids included.

For each id, `handle` sees every event once, in the order of the log. That
holds across everything a hive does to its runs:

- **Idle stops.** A run that stops for idleness has sent every event first;
  the run woken after it carries on where it ended.
- **Crashes.** A run can apply an event and crash before it sends it. When
  the hive restarts the run, the projection learns how far the log goes,
  reads the events it missed from the log, and works out the state after each
  by replaying the log with the hive's `apply`.
- **Overlap.** An event can arrive twice, once from the log and once from a
  run, when the projection starts while runs are busy. Each event's `n` (its
  place in the log) says which ones were handled already.

Events of different ids are not ordered with each other.

`ids` lists the logs that exist. For `disk.logs(dir)` it is
`fn() { disk.ids(dir) }`. An id it leaves out is still picked up, whole, the
first time its run wakes. Memory logs can't be listed: pass the ids you know,
or `fn() { Ok([]) }`.

## Waiting for it

`hive.caught_up(projection, timeout)` waits until the projection has handled
every event that any run applied before the call, and returns the value. Use
it as a flush:

```gleam
let assert Ok(_) = hive.append(bees, "match-42", 5)
let assert Ok(totals) = hive.caught_up(totals, 1000)
assert dict.get(totals, "match-42") == Ok(5)
```

It returns `Error(NoReply)` if that takes longer than `timeout`,
`Error(LogFailed(_))` if a log it had to read couldn't be read (it tries again
next time), and `Error(HiveStopped)` once the hive has stopped.

## Side effects

`handle` runs in the projection's own process, one event at a time. It can
write files, send messages or print protocol lines without any locking:

```gleam
hive.project(
  bees,
  ids: fn() { disk.ids(dir) },
  init: dict.new(),
  handle: fn(rows, id, _logged, state) {
    let row = index_row(id, state)
    case dict.get(rows, id) == Ok(row) {
      // Nothing changed for this id: no write.
      True -> rows
      False -> {
        let rows = dict.insert(rows, id, row)
        write_index(dir <> "/index.txt", dict.values(rows))
        rows
      }
    }
  },
)
```

Don't call the hive from `handle` and wait on the projection: `handle` runs
inside it.

A projection keeps its value in memory. One started after the program
restarts reads every log from the start again, so if `handle` writes
something outside the BEAM, make it safe to redo: write a whole file, not a
line appended to one.

## Telling the start apart

On start, `handle` sees every old event again, so the side effect above runs
once per old event before the projection is even caught up. `project_with`
splits the start off: `replay` folds the events read from the logs on start,
`replayed` runs once with the value they give, and `handle` gets every event
after that.

```gleam
hive.project_with(
  bees,
  ids: fn() { disk.ids(dir) },
  init: dict.new(),
  // On start: build the rows, no writes.
  replay: fn(rows, id, _logged, state) {
    dict.insert(rows, id, index_row(id, state))
  },
  // Once, when every log is read: one write.
  replayed: fn(rows) {
    write_index(dir <> "/index.txt", dict.values(rows))
    rows
  },
  // Every event after that: a write when a row changes.
  handle: fn(rows, id, _logged, state) {
    let rows = dict.insert(rows, id, index_row(id, state))
    write_index(dir <> "/index.txt", dict.values(rows))
    rows
  },
)
```

`replay` gets only the events in the logs of the ids `ids` listed. An id it
left out, read whole when its run first wakes, goes to `handle`, old events
and all.

## Lifetime

The projection is linked to the process that starts it: a `handle` that
crashes takes that process down too, so a broken projection never goes
quiet. It stops by itself when the hive stops. `hive.stop_projection` stops it
earlier.

## Compared with `hive.subscribe`

`hive.subscribe(hive, id)` follows one id. After a crash it sends
`Current(n, state)`: the state is right, but the events the crashed run
applied without sending are folded into it rather than sent one by one. A
projection sends each of them. Use `subscribe` for a live view of one id (a
page showing a match), a projection for anything built from every event.
