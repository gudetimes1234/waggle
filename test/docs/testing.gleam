//// The samples of docs/testing.md, compiled and run by `gleam test`;
//// docs_test checks each one is here.

import gleam/erlang/process
import gleam/int
import waggle
import waggle/disk
import waggle/hive
import waggle/process as child
import waggle/testing

pub fn testing_guide_test() {
  let dir = testing.temp_dir("replay")
  let assert Ok(bees) =
    hive.new(disk.logs(dir), fn(_id) { 0 }, fn(total, n) { total + n })
    |> hive.start
  let assert Ok(5) = hive.append(bees, "run-1", 5)

  let assert Ok(run) = hive.wake(bees, "run-1")
  testing.kill_and_wait(waggle.pid(run))

  assert testing.eventually(within: 2000, check: fn() {
    hive.get(bees, "run-1") == Ok(5)
  })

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
  int.range(from: 0, to: 20, with: Nil, run: fn(_, _) {
    let assert Ok(_) = hive.append(bees, "run-1", 1)
    process.sleep(10)
  })

  let kills = testing.stop_chaos(chaos)
  assert kills > 0
  assert hive.get(bees, "run-1") == Ok(25)

  let assert Ok(sleeper) = child.new("sleep", ["31.4159"]) |> child.start
  let os_pid = child.os_pid(sleeper)
  child.stop(sleeper)
  leftover_os_processes(os_pid)
  hive.stop(bees)
}

fn leftover_os_processes(os_pid: Int) {
  assert testing.eventually(within: 2000, check: fn() {
    testing.os_processes_matching("sleep 31.4159") == []
  })
  assert !testing.os_process_alive(os_pid)
}
