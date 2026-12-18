//// Stopping work kills the programs it started before the stop returns, on
//// a plain run and on a hive run alike: `waggle.stop`, `hive.cancel` and
//// `hive.stop`, for `waggle/command` and `waggle/process` children. An app
//// that halts right after `hive.stop` must not leave a child running.

import gleam/erlang/process
import waggle
import waggle/command
import waggle/disk
import waggle/hive
import waggle/process as child
import waggle/testing

fn sum(total: Int, n: Int) -> Int {
  total + n
}

fn plain_run() -> waggle.Run(Int, Int) {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  run
}

fn hive_of(name: String) {
  let assert Ok(bees) =
    hive.new(disk.logs(testing.temp_dir(name)), fn(_) { 0 }, sum)
    |> hive.start
  bees
}

/// Work that runs `sleep <marker>` through waggle/command until stopped.
fn command_work(run, marker: String) -> waggle.Work {
  waggle.background(run, fn() {
    let _ = command.new("/bin/sh", ["-c", "sleep " <> marker]) |> command.run
    1
  })
}

/// Work that keeps `sleep <marker>` open through waggle/process.
fn process_work(run, marker: String) -> waggle.Work {
  waggle.background(run, fn() {
    let assert Ok(sleeper) = child.new("sleep", [marker]) |> child.start
    let _ = child.receive(sleeper, 60_000)
    1
  })
}

fn started(marker: String) -> Nil {
  assert testing.eventually(within: 2000, check: fn() {
    testing.os_processes_matching("sleep " <> marker) != []
  })
}

/// Gone the moment the stop returned: no wait, no polling.
fn gone_now(marker: String) -> Nil {
  assert testing.os_processes_matching("sleep " <> marker) == []
}

pub fn plain_run_stop_kills_command_test() {
  let work = command_work(plain_run(), "23.4561")
  started("23.4561")
  waggle.stop(work)
  gone_now("23.4561")
}

pub fn hive_run_stop_kills_command_test() {
  let bees = hive_of("stop-command")
  let assert Ok(run) = hive.wake(bees, "x")
  let work = command_work(run, "23.4562")
  started("23.4562")
  waggle.stop(work)
  gone_now("23.4562")
  hive.stop(bees)
}

pub fn hive_cancel_kills_command_test() {
  let bees = hive_of("cancel-command")
  let assert Ok(run) = hive.wake(bees, "x")
  let _ = command_work(run, "23.4563")
  started("23.4563")
  hive.cancel(bees, "x")
  gone_now("23.4563")
  hive.stop(bees)
}

pub fn hive_stop_kills_command_test() {
  let bees = hive_of("hive-stop-command")
  let assert Ok(run) = hive.wake(bees, "x")
  let _ = command_work(run, "23.4564")
  started("23.4564")
  hive.stop(bees)
  gone_now("23.4564")
}

pub fn hive_run_stop_kills_process_test() {
  let bees = hive_of("stop-process")
  let assert Ok(run) = hive.wake(bees, "x")
  let work = process_work(run, "23.4565")
  started("23.4565")
  waggle.stop(work)
  gone_now("23.4565")
  hive.stop(bees)
}

pub fn hive_stop_kills_process_test() {
  let bees = hive_of("hive-stop-process")
  let assert Ok(run) = hive.wake(bees, "x")
  let _ = process_work(run, "23.4566")
  started("23.4566")
  hive.stop(bees)
  gone_now("23.4566")
}

pub fn hive_stop_kills_worker_command_test() {
  let bees = hive_of("hive-stop-worker")
  let assert Ok(run) = hive.wake(bees, "x")
  let _ =
    waggle.start_worker(
      run,
      fn(_inbox, _emit) {
        let _ = command.new("/bin/sh", ["-c", "sleep 23.4567"]) |> command.run
        1
      },
      waggle.options(),
    )
  started("23.4567")
  hive.stop(bees)
  gone_now("23.4567")
  process.sleep(0)
}
