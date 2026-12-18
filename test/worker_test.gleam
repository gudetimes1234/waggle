import gleam/erlang/process
import waggle.{ReplyTimedOut, WorkerCrashed, WorkerTimedOut}
import waggle/hive
import waggle/testing

fn sum(state: Int, event: Int) -> Int {
  state + event
}

fn new_run() -> waggle.Run(Int, Int) {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, sum)
  run
}

type Order {
  Add(Int)
  Done
}

// A worker that adds what it is told, as events, until told it is done;
// then its result is the number of orders it took.
fn adder(orders, emit) -> Int {
  adder_loop(orders, emit, 0)
}

fn adder_loop(orders, emit: fn(Int) -> Result(Int, waggle.RunError), taken) {
  case process.receive_forever(orders) {
    Add(n) -> {
      let assert Ok(_) = emit(n)
      adder_loop(orders, emit, taken + 1)
    }
    Done -> 1000 * taken
  }
}

// Messages arrive in order, each emitted event is in the state when `emit`
// returns, and the result comes last.
pub fn worker_takes_messages_and_emits_test() {
  let run = new_run()
  let seen = process.new_subject()
  let worker =
    waggle.start_worker(
      run,
      fn(orders, emit) {
        let result = adder(orders, emit)
        process.send(seen, result)
        result
      },
      waggle.options(),
    )
  waggle.send(worker, Add(1))
  waggle.send(worker, Add(2))
  process.send(waggle.inbox(worker), Add(3))
  assert testing.eventually(within: 1000, check: fn() {
    waggle.snapshot(run) == Ok(6)
  })
  waggle.send(worker, Done)
  assert waggle.await(waggle.work(worker), 1000) == Ok(Nil)
  assert waggle.snapshot(run) == Ok(3006)
  assert waggle.n(run) == Ok(4)
}

// A worker that doesn't answer a message in time is killed, with its
// cleanups, and its failure event is appended. Time spent waiting for a
// message doesn't count.
pub fn reply_timeout_test() {
  let run = new_run()
  let cleaned = process.new_subject()
  let worker =
    waggle.start_worker(
      run,
      fn(orders, emit) {
        waggle.defer_cleanup(fn() { process.send(cleaned, Nil) })
        // Answers the first order, then sits on the second.
        let assert Add(n) = process.receive_forever(orders)
        let assert Ok(_) = emit(n)
        let _ = process.receive_forever(orders)
        process.sleep(10_000)
        0
      },
      waggle.options()
        |> waggle.reply_timeout(100)
        |> waggle.on_failure(fn(failure) {
          case failure {
            ReplyTimedOut -> 7000
            WorkerTimedOut -> 8000
            WorkerCrashed(_) -> 9000
          }
        }),
    )
  // Waiting with nothing to answer: no timeout.
  process.sleep(250)
  assert waggle.await(waggle.work(worker), 0) == Error(Nil)
  waggle.send(worker, Add(5))
  assert testing.eventually(within: 1000, check: fn() {
    waggle.snapshot(run) == Ok(5)
  })
  process.sleep(150)
  assert waggle.await(waggle.work(worker), 0) == Error(Nil)
  waggle.send(worker, Add(1))
  assert waggle.await(waggle.work(worker), 2000) == Ok(Nil)
  assert process.receive(cleaned, 0) == Ok(Nil)
  assert waggle.snapshot(run) == Ok(7005)
}

// Stopping one worker leaves the other alone.
pub fn stop_one_worker_test() {
  let run = new_run()
  let one = waggle.start_worker(run, adder, waggle.options())
  let two = waggle.start_worker(run, adder, waggle.options())
  waggle.stop(waggle.work(one))
  assert waggle.await(waggle.work(one), 0) == Ok(Nil)
  waggle.send(one, Add(100))
  waggle.send(two, Add(2))
  assert testing.eventually(within: 1000, check: fn() {
    waggle.snapshot(run) == Ok(2)
  })
  waggle.send(two, Done)
  assert waggle.await(waggle.work(two), 1000) == Ok(Nil)
  assert waggle.snapshot(run) == Ok(1002)
}

// A worker keeps going when its hive run crashes: messages still reach it,
// what it emits goes to the run that replaced the old one, that run counts
// it as busy (no idle stop), and stopping the worker still runs its
// cleanups.
pub fn worker_outlives_its_run_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) =
    hive.new(logs, fn(_) { 0 }, sum) |> hive.idle_after(30) |> hive.start
  let cleaned = process.new_subject()
  let assert Ok(first) = hive.wake(bees, "a")
  let worker =
    waggle.start_worker(
      first,
      fn(orders, emit) {
        waggle.defer_cleanup(fn() { process.send(cleaned, Nil) })
        adder(orders, emit)
      },
      waggle.options(),
    )
  waggle.send(worker, Add(1))
  assert testing.eventually(within: 1000, check: fn() {
    hive.get(bees, "a") == Ok(1)
  })
  testing.kill_and_wait(waggle.pid(first))
  waggle.send(worker, Add(2))
  assert testing.eventually(within: 2000, check: fn() {
    hive.get(bees, "a") == Ok(3)
  })
  let assert Ok(second) = hive.wake(bees, "a")
  assert waggle.pid(second) != waggle.pid(first)

  // Busy: the new run stays awake well past its idle time.
  process.sleep(200)
  assert hive.awake(bees) == 1

  waggle.stop(waggle.work(worker))
  assert process.receive(cleaned, 0) == Ok(Nil)
  assert hive.get(bees, "a") == Ok(3)
  assert testing.eventually(within: 1000, check: fn() { hive.awake(bees) == 0 })
}

// `waggle.cancel` and `hive.cancel` stop workers like any work.
pub fn cancel_stops_workers_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { 0 }, sum) |> hive.start
  let assert Ok(run) = hive.wake(bees, "a")
  let one = waggle.start_worker(run, adder, waggle.options())
  waggle.cancel(run)
  assert waggle.await(waggle.work(one), 1000) == Ok(Nil)
  let two = waggle.start_worker(run, adder, waggle.options())
  hive.cancel(bees, "a")
  assert waggle.await(waggle.work(two), 0) == Ok(Nil)
}
