//// The sample of README.md, compiled by `gleam test`; docs_test checks it
//// is here, and readme_test runs it.

import gleam/int
import gleam/io
import waggle
import waggle/disk
import waggle/hive

// How one event changes the state. Pure: a replay depends on it.
fn apply(total: Int, event: Int) -> Int {
  total + event
}

pub fn main() {
  // One run per id, each with a log file under ./runs.
  let assert Ok(bees) =
    hive.new(disk.logs("runs"), fn(_id) { 0 }, apply) |> hive.start

  // Wakes the run for "match-42" (starting it and replaying its log if it
  // is asleep), appends to it, and returns the state once the event is on
  // disk.
  let assert Ok(total) = hive.append(bees, "match-42", 5)

  // Slow work, such as a model call, runs in its own process. What it
  // returns is appended as an event when it lands.
  let assert Ok(run) = hive.wake(bees, "match-42")
  let work = waggle.background(run, fn() { 10 })
  let assert Ok(Nil) = waggle.await(work, 5000)

  let assert Ok(after) = hive.get(bees, "match-42")
  io.println(int.to_string(total) <> " then " <> int.to_string(after))
  // The first time: "5 then 15". The second: "20 then 30", read back from
  // the log.
  hive.stop(bees)
}
