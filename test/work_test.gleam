import gleam/erlang/process
import gleam/list
import waggle.{
  BranchCrashed, BranchTimedOut, Crashed, NoneAccepted, RaceTimedOut, TimedOut,
}
import waggle/hive

fn sum(state: Int, event: Int) -> Int {
  state + event
}

fn new_run() -> waggle.Run(Int, Int) {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  run
}

fn background_code(failure: waggle.BackgroundFailure) -> Int {
  case failure {
    TimedOut -> 1000
    Crashed(_) -> 2000
  }
}

fn race_code(failure: waggle.RaceFailure) -> Int {
  case failure {
    RaceTimedOut -> 1000
    NoneAccepted -> 3000
  }
}

fn branch_code(failure: waggle.BranchFailure) -> Int {
  case failure {
    BranchTimedOut -> 1000
    BranchCrashed(_) -> 2000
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
  let work =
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
        |> waggle.on_failure(background_code),
    )
  let assert Ok(os) = process.receive(child, 1000)
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("on_cancel")
  assert !process.is_alive(os)
  assert waggle.snapshot(run) == Ok(1000)
}

// Work that finishes in time appends its result, and no cleanup runs.
pub fn background_in_time_appends_its_result_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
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
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(7)
  assert process.receive(cleaned, 600) == Error(Nil)
}

// A crash is reported as an event when asked for, and deferred cleanups run.
pub fn background_crash_is_reported_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
    waggle.background_with(
      run,
      fn() {
        waggle.defer_cleanup(fn() { process.send(cleaned, "deferred") })
        panic as "the model client blew up"
      },
      waggle.options() |> waggle.on_failure(background_code),
    )
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("deferred")
  assert waggle.snapshot(run) == Ok(2000)
}

// `cancel` stops the work, runs its cleanups (killing the program it
// started), and appends nothing.
pub fn cancel_runs_cleanups_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let child = process.new_subject()
  let work =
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
        |> waggle.on_failure(background_code),
    )
  let assert Ok(os) = process.receive(child, 1000)
  waggle.cancel(run)
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("on_cancel")
  assert !process.is_alive(os)
  assert waggle.snapshot(run) == Ok(0)
}

// `stop` stops the work and returns once its cleanups have run.
pub fn stop_waits_for_cleanups_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let started = process.new_subject()
  let work =
    waggle.background_with(
      run,
      fn() {
        waggle.defer_cleanup(fn() {
          // A slow cleanup: `stop` still waits for it.
          process.sleep(50)
          process.send(cleaned, "deferred")
        })
        process.send(started, Nil)
        process.sleep(10_000)
        1
      },
      waggle.options()
        |> waggle.on_cancel(fn() { process.send(cleaned, "on_cancel") })
        |> waggle.on_failure(background_code),
    )
  let assert Ok(Nil) = process.receive(started, 1000)
  waggle.stop(work)
  // Both cleanups ran before `stop` returned.
  assert process.receive(cleaned, 0) == Ok("deferred")
  assert process.receive(cleaned, 0) == Ok("on_cancel")
  assert waggle.await(work, 0) == Ok(Nil)
  assert waggle.snapshot(run) == Ok(0)
}

// `stop` on work that has already ended does nothing.
pub fn stop_after_the_end_is_harmless_test() {
  let run = new_run()
  let work = waggle.background(run, fn() { 3 })
  let assert Ok(Nil) = waggle.await(work, 1000)
  waggle.stop(work)
  assert waggle.snapshot(run) == Ok(3)
}

// `await` gives up after its timeout while the work runs on.
pub fn await_times_out_test() {
  let run = new_run()
  let work =
    waggle.background(run, fn() {
      process.sleep(200)
      3
    })
  assert waggle.await(work, 20) == Error(Nil)
  assert waggle.await(work, 1000) == Ok(Nil)
  assert waggle.snapshot(run) == Ok(3)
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
  let work =
    waggle.race_with(
      run,
      [fn() { panic as "small model down" }, fn() { panic as "big model down" }],
      fn(_) { True },
      waggle.options() |> waggle.on_failure(race_code),
    )
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(3000)
}

// Plain `race` also stops at once when its candidates crash.
pub fn race_does_not_wait_for_crashed_candidates_test() {
  let run = new_run()
  let work = waggle.race(run, [fn() { panic as "down" }], fn(_) { True })
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(0)
}

// A crashed candidate doesn't stop a later one from winning.
pub fn race_crash_then_winner_test() {
  let run = new_run()
  let work =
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
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(5)
}

// The losers are killed and their cleanups run.
pub fn race_losers_clean_up_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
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
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("slow cleaned")
  assert waggle.snapshot(run) == Ok(2)
}

// A race past its timeout kills every candidate, cleans up, and appends the
// failure event.
pub fn race_times_out_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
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
        |> waggle.on_failure(race_code),
    )
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("candidate")
  assert process.receive(cleaned, 0) == Ok("race")
  assert waggle.snapshot(run) == Ok(1000)
}

// A plain race has no time limit of its own: it waits for its candidates.
pub fn race_has_no_default_limit_test() {
  let run = new_run()
  let work =
    waggle.race(
      run,
      [
        fn() {
          process.sleep(300)
          4
        },
      ],
      fn(_) { True },
    )
  assert waggle.await(work, 100) == Error(Nil)
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(4)
}

// `cancel` reaches a race's candidates through the race's watcher, which the
// run tracks.
pub fn cancel_stops_a_race_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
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
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("candidate")
  assert process.receive(cleaned, 0) == Ok("race")
  assert waggle.snapshot(run) == Ok(0)
}

// ---------------------------------------------------------------- gather

// A gather past its timeout kills the branches still running, appends a
// failure for each, and then `done`.
pub fn gather_times_out_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
    waggle.gather_with(
      run,
      [
        fn() { 1 },
        fn() {
          waggle.defer_cleanup(fn() { process.send(cleaned, "branch") })
          process.sleep(10_000)
          5
        },
        fn() {
          process.sleep(10_000)
          5
        },
      ],
      10_000,
      waggle.options()
        |> waggle.timeout(80)
        |> waggle.on_cancel(fn() { process.send(cleaned, "gather") })
        |> waggle.on_failure(branch_code),
    )
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert process.receive(cleaned, 0) == Ok("branch")
  assert process.receive(cleaned, 0) == Ok("gather")
  // 1, two timed-out branches, then done.
  assert waggle.snapshot(run) == Ok(1 + 1000 + 1000 + 10_000)
}

// A crashed branch gives `BranchCrashed`.
pub fn gather_branch_crash_test() {
  let run = new_run()
  let work =
    waggle.gather_with(
      run,
      [fn() { 1 }, fn() { panic as "down" }],
      10_000,
      waggle.options() |> waggle.on_failure(branch_code),
    )
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(1 + 2000 + 10_000)
}

// A stopped gather appends nothing more, not even `done`.
pub fn stopped_gather_appends_nothing_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let work =
    waggle.gather_with(
      run,
      [
        fn() {
          waggle.defer_cleanup(fn() { process.send(cleaned, "branch") })
          process.sleep(10_000)
          5
        },
      ],
      10_000,
      waggle.options() |> waggle.on_failure(branch_code),
    )
  process.sleep(20)
  waggle.stop(work)
  assert process.receive(cleaned, 0) == Ok("branch")
  assert waggle.snapshot(run) == Ok(0)
}

// ---------------------------------------------------------------- hive

// A result that lands after its hive run crashed goes to the run that
// replaced it, instead of being lost.
pub fn background_result_reaches_the_restarted_run_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(run) = hive.wake(bees, "a")
  let work =
    waggle.background(run, fn() {
      process.sleep(100)
      5
    })
  // The run dies while the work is still running.
  process.kill(waggle.pid(run))
  let assert Ok(0) = hive.get(bees, "a")

  let assert Ok(Nil) = waggle.await(work, 1000)
  assert hive.get(bees, "a") == Ok(5)
}

// `hive.cancel` reaches work started by an earlier run of the id: the run
// that started it crashed; the run that replaced it takes the work over.
pub fn hive_cancel_reaches_earlier_work_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let cleaned = process.new_subject()
  let started = process.new_subject()
  let assert Ok(first) = hive.wake(bees, "a")
  let work =
    waggle.background_with(
      first,
      fn() {
        waggle.defer_cleanup(fn() { process.send(cleaned, "deferred") })
        process.send(started, Nil)
        process.sleep(10_000)
        5
      },
      waggle.options()
        |> waggle.on_cancel(fn() { process.send(cleaned, "on_cancel") }),
    )
  let assert Ok(Nil) = process.receive(started, 1000)
  process.kill(waggle.pid(first))
  let assert Ok(second) = hive.wake(bees, "a")
  assert waggle.pid(second) != waggle.pid(first)

  // The new run has taken the work over: cancelling it reaches the work.
  waggle.cancel(second)
  assert waggle.await(work, 2000) == Ok(Nil)
  assert process.receive(cleaned, 0) == Ok("deferred")
  assert process.receive(cleaned, 0) == Ok("on_cancel")

  // `hive.cancel` reaches work whose run crashed, without waking the id.
  let work =
    waggle.background_with(
      second,
      fn() {
        waggle.defer_cleanup(fn() { process.send(cleaned, "deferred") })
        process.send(started, Nil)
        process.sleep(10_000)
        5
      },
      waggle.options(),
    )
  let assert Ok(Nil) = process.receive(started, 1000)
  process.kill(waggle.pid(second))
  hive.cancel(bees, "a")
  assert process.receive(cleaned, 0) == Ok("deferred")
  assert waggle.await(work, 0) == Ok(Nil)
  assert hive.get(bees, "a") == Ok(0)
}

// `hive.cancel` stops only the work of its id.
pub fn hive_cancel_is_per_id_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(a) = hive.wake(bees, "a")
  let assert Ok(b) = hive.wake(bees, "b")
  let slow = fn() {
    process.sleep(100)
    5
  }
  let work_a = waggle.background(a, slow)
  let work_b = waggle.background(b, slow)
  hive.cancel(bees, "a")
  assert waggle.await(work_a, 0) == Ok(Nil)
  let assert Ok(Nil) = waggle.await(work_b, 1000)
  assert hive.get(bees, "a") == Ok(0)
  assert hive.get(bees, "b") == Ok(5)
}

// `hive.stop` stops all work, waits for every cleanup, then stops the hive.
pub fn hive_stop_waits_for_cleanups_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let cleaned = process.new_subject()
  let started = process.new_subject()
  let ids = ["a", "b", "c"]
  let works =
    ids
    |> list.map(fn(id) {
      let assert Ok(run) = hive.wake(bees, id)
      waggle.background_with(
        run,
        fn() {
          waggle.defer_cleanup(fn() {
            process.sleep(30)
            process.send(cleaned, id)
          })
          process.send(started, Nil)
          process.sleep(10_000)
          5
        },
        waggle.options(),
      )
    })
  list.each(ids, fn(_) {
    let assert Ok(Nil) = process.receive(started, 1000)
  })

  hive.stop(bees)
  // Every cleanup ran before `stop` returned.
  list.each(ids, fn(_) {
    let assert Ok(_) = process.receive(cleaned, 0)
  })
  list.each(works, fn(work) {
    assert waggle.await(work, 0) == Ok(Nil)
  })
  assert !hive.is_running(bees)
}

// `is_running` says whether work is still going; once it says no, the
// result is in the state.
pub fn is_running_test() {
  let run = new_run()
  let work =
    waggle.background(run, fn() {
      process.sleep(100)
      4
    })
  assert waggle.is_running(work)
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert !waggle.is_running(work)
  assert waggle.snapshot(run) == Ok(4)
  let stopped =
    waggle.background(run, fn() {
      process.sleep(10_000)
      1
    })
  waggle.stop(stopped)
  assert !waggle.is_running(stopped)
}
