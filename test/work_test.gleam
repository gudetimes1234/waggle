import gleam/erlang/process
import waggle.{Crashed, NoneAccepted, TimedOut}
import waggle/hive

fn sum(state: Int, event: Int) -> Int {
  state + event
}

fn new_run() -> waggle.Run(Int, Int) {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  run
}

fn failure_code(ending: waggle.Ending) -> Int {
  case ending {
    TimedOut -> 1000
    Crashed(_) -> 2000
    NoneAccepted -> 3000
    waggle.Cancelled -> 4000
  }
}

// Stands in for a program the work started outside the BEAM.
fn fake_os_child() -> process.Pid {
  process.spawn_unlinked(fn() { process.sleep(60_000) })
}

// ---------------------------------------------------------------- background

// Work that runs past its timeout is killed, its cleanups run, and the
// failure event is appended.
pub fn background_times_out_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let child = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        let os = fake_os_child()
        process.send(child, os)
        waggle.defer_cleanup(fn() { process.kill(os) })
        process.sleep(10_000)
        1
      },
      waggle.options()
        |> waggle.timeout(50)
        |> waggle.on_cancel(fn() { process.send(cleaned, "on_cancel") })
        |> waggle.on_failure(failure_code),
    )
  let assert Ok(os) = process.receive(child, 1000)
  assert process.receive(cleaned, 1000) == Ok("on_cancel")
  process.sleep(20)
  assert !process.is_alive(os)
  assert waggle.snapshot(run) == 1000
}

// Work that finishes in time appends its result, and no cleanup runs.
pub fn background_in_time_appends_its_result_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        waggle.defer_cleanup(fn() { process.send(cleaned, "deferred") })
        7
      },
      waggle.options()
        |> waggle.timeout(500)
        |> waggle.on_cancel(fn() { process.send(cleaned, "on_cancel") }),
    )
  process.sleep(50)
  assert waggle.snapshot(run) == 7
  assert process.receive(cleaned, 600) == Error(Nil)
}

// A crash is reported as an event when asked for, and deferred cleanups run.
pub fn background_crash_is_reported_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        waggle.defer_cleanup(fn() { process.send(cleaned, "deferred") })
        panic as "the model client blew up"
      },
      waggle.options() |> waggle.on_failure(failure_code),
    )
  assert process.receive(cleaned, 1000) == Ok("deferred")
  process.sleep(20)
  assert waggle.snapshot(run) == 2000
}

// `cancel` stops the work, runs its cleanups (killing the program it
// started), and appends nothing.
pub fn cancel_runs_cleanups_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let child = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        let os = fake_os_child()
        waggle.defer_cleanup(fn() { process.kill(os) })
        process.send(child, os)
        process.sleep(10_000)
        1
      },
      waggle.options()
        |> waggle.on_cancel(fn() { process.send(cleaned, "on_cancel") })
        |> waggle.on_failure(failure_code),
    )
  let assert Ok(os) = process.receive(child, 1000)
  waggle.cancel(run)
  assert process.receive(cleaned, 1000) == Ok("on_cancel")
  assert !process.is_alive(os)
  process.sleep(20)
  assert waggle.snapshot(run) == 0
}

// A cleanup that crashes doesn't stop the others.
pub fn crashing_cleanup_is_ignored_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        waggle.defer_cleanup(fn() { panic as "cleanup failed" })
        process.sleep(10_000)
        1
      },
      waggle.options()
        |> waggle.timeout(20)
        |> waggle.on_cancel(fn() { process.send(cleaned, Nil) }),
    )
  assert process.receive(cleaned, 1000) == Ok(Nil)
}

// `defer_cleanup` outside background work does nothing.
pub fn defer_cleanup_outside_work_does_nothing_test() {
  waggle.defer_cleanup(fn() { panic as "never runs" })
}

// ---------------------------------------------------------------- race

// Candidates that crash count as rejected at once: the race doesn't wait for
// a timer, and reports that none was accepted.
pub fn race_with_crashed_candidates_ends_at_once_test() {
  let run = new_run()
  let watcher =
    waggle.race_with(
      run,
      [fn() { panic as "small model down" }, fn() { panic as "big model down" }],
      fn(_) { True },
      waggle.options() |> waggle.on_failure(failure_code),
    )
  process.sleep(100)
  assert !process.is_alive(watcher)
  assert waggle.snapshot(run) == 3000
}

// Plain `race` also stops at once when its candidates crash.
pub fn race_does_not_wait_for_crashed_candidates_test() {
  let run = new_run()
  let watcher = waggle.race(run, [fn() { panic as "down" }], fn(_) { True })
  process.sleep(100)
  assert !process.is_alive(watcher)
  assert waggle.snapshot(run) == 0
}

// A crashed candidate doesn't stop a later one from winning.
pub fn race_crash_then_winner_test() {
  let run = new_run()
  let _ =
    waggle.race(
      run,
      [
        fn() { panic as "down" },
        fn() {
          process.sleep(30)
          5
        },
      ],
      fn(_) { True },
    )
  process.sleep(150)
  assert waggle.snapshot(run) == 5
}

// The losers are killed and their cleanups run.
pub fn race_losers_clean_up_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let _ =
    waggle.race(
      run,
      [
        fn() {
          waggle.defer_cleanup(fn() { process.send(cleaned, "slow cleaned") })
          process.sleep(10_000)
          100
        },
        fn() {
          process.sleep(30)
          2
        },
      ],
      fn(_) { True },
    )
  assert process.receive(cleaned, 1000) == Ok("slow cleaned")
  assert waggle.snapshot(run) == 2
}

// A race past its timeout kills every candidate, cleans up, and appends the
// failure event.
pub fn race_times_out_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let _ =
    waggle.race_with(
      run,
      [
        fn() {
          waggle.defer_cleanup(fn() { process.send(cleaned, "candidate") })
          process.sleep(10_000)
          1
        },
      ],
      fn(_) { True },
      waggle.options()
        |> waggle.timeout(50)
        |> waggle.on_cancel(fn() { process.send(cleaned, "race") })
        |> waggle.on_failure(failure_code),
    )
  assert process.receive(cleaned, 1000) == Ok("candidate")
  assert process.receive(cleaned, 1000) == Ok("race")
  process.sleep(20)
  assert waggle.snapshot(run) == 1000
}

// `cancel` reaches a race's candidates through the race's watcher, which the
// run now tracks.
pub fn cancel_stops_a_race_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let watcher =
    waggle.race_with(
      run,
      [
        fn() {
          waggle.defer_cleanup(fn() { process.send(cleaned, "candidate") })
          process.sleep(10_000)
          1
        },
      ],
      fn(_) { True },
      waggle.options()
        |> waggle.on_cancel(fn() { process.send(cleaned, "race") }),
    )
  process.sleep(20)
  waggle.cancel(run)
  assert process.receive(cleaned, 1000) == Ok("candidate")
  assert process.receive(cleaned, 1000) == Ok("race")
  process.sleep(20)
  assert !process.is_alive(watcher)
  assert waggle.snapshot(run) == 0
}

// A result that lands after its hive run crashed goes to the run that
// replaced it, instead of being lost.
pub fn background_result_reaches_the_restarted_run_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(run) = hive.wake(bees, "a")
  let _ =
    waggle.background(run, fn() {
      process.sleep(100)
      5
    })
  // The run dies while the work is still running.
  process.kill(waggle.pid(run))
  let assert Ok(0) = hive.get(bees, "a")

  process.sleep(200)
  assert hive.get(bees, "a") == Ok(5)
}
