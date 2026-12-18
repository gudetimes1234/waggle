//// waggle/testing's helpers, used the way a test would.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import waggle/command
import waggle/testing

pub fn temp_dir_is_fresh_and_unique_test() {
  let a = testing.temp_dir("same-name")
  let b = testing.temp_dir("same-name")
  assert a != b
  assert string.contains(a, "/build/test-tmp/same-name-")
  let assert Ok(out) = command.new("ls", ["-A", a]) |> command.run
  assert out == command.Output(0, "", "")
}

pub fn kill_and_wait_test() {
  let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
  testing.kill_and_wait(pid)
  assert !process.is_alive(pid)
  // A process that is gone already returns at once.
  testing.kill_and_wait(pid)
}

pub fn eventually_test() {
  let pid = process.spawn_unlinked(fn() { process.sleep(50) })
  assert testing.eventually(within: 2000, check: fn() { !process.is_alive(pid) })
  assert !testing.eventually(within: 30, check: fn() { False })
  // A check that crashes counts as False.
  assert !testing.eventually(within: 30, check: fn() { panic as "no" })
}

// The killer kills whatever `target` returns, `max` times, then waits to be
// stopped; it says how many it killed.
pub fn chaos_kills_up_to_max_test() {
  let victims = process.new_subject()
  let chaos =
    testing.chaos(
      fn() {
        let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
        process.send(victims, pid)
        Ok(pid)
      },
      every: 5,
      max: 10,
    )
  let killed =
    int.range(from: 0, to: 10, with: [], run: fn(acc, _) {
      let assert Ok(pid) = process.receive(victims, 2000)
      [pid, ..acc]
    })
  // No eleventh victim.
  assert process.receive(victims, 100) == Error(Nil)
  assert testing.stop_chaos(chaos) == 10
  assert list.all(killed, fn(pid) { !process.is_alive(pid) })
}

// A target that isn't there, or crashes, is skipped.
pub fn chaos_skips_missing_targets_test() {
  let missing = testing.chaos(fn() { Error(Nil) }, every: 5, max: 10)
  let crashing = testing.chaos(fn() { panic as "no target" }, every: 5, max: 10)
  process.sleep(60)
  assert testing.stop_chaos(missing) == 0
  assert testing.stop_chaos(crashing) == 0
}

pub fn os_process_checks_test() {
  let marker = "sleep 37." <> int.to_string(100_000 + int.random(899_999))
  let caller =
    process.spawn_unlinked(fn() {
      command.new("/bin/sh", ["-c", "exec " <> marker])
      |> command.run
    })
  assert testing.eventually(within: 3000, check: fn() {
    testing.os_processes_matching(marker) != []
  })
  let assert [os_pid] = testing.os_processes_matching(marker)
  assert testing.os_process_alive(os_pid)
  testing.kill_and_wait(caller)
  assert testing.eventually(within: 3000, check: fn() {
    !testing.os_process_alive(os_pid)
  })
  assert testing.os_processes_matching(marker) == []
}
