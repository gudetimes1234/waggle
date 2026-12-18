# Testing

Code built on waggle is code with processes in it: runs that crash and
replay, work in the background, programs started outside the BEAM. Its tests
keep needing the same few helpers, and `waggle/testing` has them. They work in
any gleeunit test, with or without a hive.

```gleam
import waggle/testing
```

## A fresh folder

```gleam
let dir = testing.temp_dir("replay")
```

An empty folder under `build/test-tmp/` in the project, named after the test
plus the VM's OS process id, the time and a counter. Two tests, two VMs or two
runs of the suite never get the same one, so a test never reads files an
earlier run left. It is not removed afterwards: a failing test leaves its
files to look at.

## Kill a process and wait

```gleam
let assert Ok(run) = hive.wake(bees, "run-1")
testing.kill_and_wait(waggle.pid(run))
```

`process.kill` only sends the signal. `kill_and_wait` returns once the process
is really gone, so the next line of the test sees the world after the crash,
not during it. It panics if the process is still there after 5 seconds.

## Wait until something holds

```gleam
assert testing.eventually(within: 2000, check: fn() {
  hive.get(bees, "run-1") == Ok(5)
})
```

Calls `check` every 10 ms until it returns `True`, or returns `False` when
the time is up. A check that crashes counts as `False`, so it can call into a
hive that is restarting. Prefer it to a fixed `process.sleep`: it is as fast
as the thing it waits for, and it fails clearly when that never happens.

## Keep killing something

```gleam
let chaos =
  testing.chaos(
    fn() {
      case hive.wake(bees, "run-1") {
        Ok(run) -> Ok(waggle.pid(run))
        Error(_) -> Error(Nil)
      }
    },
    every: 20,
    max: 30,
  )

// ... append, subscribe, read, all while the run keeps dying ...

let kills = testing.stop_chaos(chaos)
assert kills > 0
```

A process that, about every `every` ms (at random between half and one and a
half times that), asks `target` for a process and kills it, until it has
killed `max` times. A turn where `target` returns `Error` or crashes is
skipped. `stop_chaos` stops it and says how many it killed.

Keep `max` under the hive's restart limit (100 restarts in 5 seconds by
default), or the supervisor gives up and the test fails for that reason
instead.

## Leftover OS processes

```gleam
assert testing.eventually(within: 2000, check: fn() {
  testing.os_processes_matching("sleep 31.4159") == []
})
assert !testing.os_process_alive(os_pid)
```

`os_processes_matching(pattern)` lists the ids of running OS processes whose
command line contains `pattern` (plain text, not a regex). Give the programs a
test starts an argument nothing else on the machine uses, such as an odd
`sleep` length, and match on that. `os_process_alive(os_pid)` checks one id.
Both leave out zombies, and both use `ps`, so they work on Linux and macOS.
