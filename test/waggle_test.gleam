import gleam/erlang/process
import gleam/list
import gleeunit
import waggle.{Applied, Logged}

pub fn main() -> Nil {
  gleeunit.main()
}

fn sum(state: Int, event: Int) -> Int {
  state + event
}

// A run that dies can be started again against the same log, and its state
// comes back by replaying the events.
pub fn replay_after_crash_test() {
  let assert Ok(log) = waggle.start_log()

  // Start the run from a helper process. `start` links the run to its caller,
  // so killing the run from the test process would take the test down too.
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(run) = waggle.start(log, 0, sum)
    process.send(handoff, run)
    process.sleep(10_000)
  })
  let assert Ok(run) = process.receive(handoff, 1000)

  waggle.append(run, 2)
  waggle.append(run, 3)
  assert waggle.snapshot(run) == Ok(5)

  process.kill(waggle.pid(run))

  let assert Ok(restarted) = waggle.start(log, 0, sum)
  assert waggle.snapshot(restarted) == Ok(5)
}

// The run answers snapshots while slow work is still running.
pub fn responsive_during_background_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)

  let work =
    waggle.background(run, fn() {
      process.sleep(100)
      10
    })

  assert waggle.snapshot(run) == Ok(0)
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(10)
}

// Cancelling kills the background work, so its result never lands.
pub fn cancel_stops_background_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)

  let work =
    waggle.background(run, fn() {
      process.sleep(100)
      10
    })

  waggle.cancel(run)
  let assert Ok(Nil) = waggle.await(work, 1000)
  process.sleep(150)
  assert waggle.snapshot(run) == Ok(0)
}

// The fast candidate wins, and the slow one is killed before it can append.
pub fn race_keeps_first_accepted_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)

  let work =
    waggle.race(
      run,
      [
        fn() {
          process.sleep(150)
          100
        },
        fn() {
          process.sleep(10)
          2
        },
      ],
      fn(_) { True },
    )

  let assert Ok(Nil) = waggle.await(work, 1000)
  process.sleep(200)
  assert waggle.snapshot(run) == Ok(2)
}

// A candidate that fails `accept` is skipped, and nothing is appended if no
// candidate passes.
pub fn race_skips_rejected_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)

  let work = waggle.race(run, [fn() { 1 }, fn() { 2 }], fn(event) { event > 5 })

  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(0)
}

// Two runs started on the same log fold to the same state.
pub fn replay_is_deterministic_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  waggle.append(run, 2)
  waggle.append(run, 3)
  waggle.append(run, 7)
  let live = waggle.snapshot(run)

  let assert Ok(first) = waggle.start(log, 0, sum)
  let assert Ok(second) = waggle.start(log, 0, sum)
  assert waggle.snapshot(first) == live
  assert waggle.snapshot(second) == live
}

// ---------------------------------------------------------------- streaming

// A follower gets every step in order: the event in its envelope and the
// state after it.
pub fn follow_sees_each_step_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  let assert Ok(#(0, 0, updates)) = waggle.follow(run, 1000)

  waggle.append(run, 2)
  waggle.append(run, 3)

  let assert Ok(Applied(Logged(n: 1, event: 2, ..), state: 2)) =
    process.receive(updates, 1000)
  let assert Ok(Applied(Logged(n: 2, event: 3, ..), state: 5)) =
    process.receive(updates, 1000)
}

// ---------------------------------------------------------------- time travel

// Any past state can be rebuilt from the log without a run.
pub fn state_at_and_history_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  waggle.append(run, 2)
  waggle.append(run, 3)
  waggle.append(run, 7)
  assert waggle.snapshot(run) == Ok(12)

  assert waggle.state_at(log, 0, sum, 2) == Ok(5)
  assert waggle.history(log, 0, sum) == Ok([0, 2, 5, 12])
}

// A fork starts from step n of another run and goes its own way.
pub fn fork_from_a_past_step_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  waggle.append(run, 2)
  waggle.append(run, 3)
  waggle.append(run, 7)
  let _ = waggle.snapshot(run)

  let assert Ok(other) = waggle.start_log()
  let assert Ok(Nil) = waggle.fork(log, 2, other)
  let assert Ok(forked) = waggle.start(other, 0, sum)
  waggle.append(forked, 100)

  assert waggle.snapshot(forked) == Ok(105)
  assert waggle.snapshot(run) == Ok(12)
  // The fork carries on from n = 2.
  assert waggle.n(forked) == Ok(3)
}

// ---------------------------------------------------------------- fan-out

// Every branch's result is appended. A crashing branch appends `failed`
// instead, and `done` comes last, once all are in.
pub fn gather_appends_every_branch_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)

  let work =
    waggle.gather(
      run,
      [
        fn() { 1 },
        fn() {
          process.sleep(20)
          panic as "the model timed out"
        },
        fn() {
          process.sleep(50)
          10
        },
      ],
      fn(_reason) { 100 },
      1000,
    )

  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(1111)
  let assert Ok(events) = waggle.read(log)
  let assert Ok(Logged(event: 1000, ..)) = list.last(events)
}

// ---------------------------------------------------------------- interrupts

type Review {
  Review(model: Result(String, Nil), person: Result(Bool, Nil))
}

type ReviewEvent {
  ModelSaid(String)
  PersonDecided(Bool)
}

fn review(state: Review, event: ReviewEvent) -> Review {
  case event {
    ModelSaid(answer) -> Review(..state, model: Ok(answer))
    PersonDecided(ok) -> Review(..state, person: Ok(ok))
  }
}

// A person's decision is just another event. It can land while a model call
// is still in flight, not only between steps.
pub fn person_can_decide_mid_step_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, Review(Error(Nil), Error(Nil)), review)

  let work =
    waggle.background(run, fn() {
      process.sleep(150)
      ModelSaid("same company")
    })
  waggle.append(run, PersonDecided(False))

  assert waggle.snapshot(run) == Ok(Review(Error(Nil), Ok(False)))
  let assert Ok(Nil) = waggle.await(work, 1000)
  assert waggle.snapshot(run) == Ok(Review(Ok("same company"), Ok(False)))
}
