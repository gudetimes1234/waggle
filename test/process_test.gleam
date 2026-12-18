//// waggle/process against real programs: cat, sh, sleep.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import waggle
import waggle/command
import waggle/hive
import waggle/process as child
import waggle/testing

fn sh(script: String) -> child.Program {
  child.new("/bin/sh", ["-c", script])
}

/// A `sleep` with a length no other test or program uses.
fn marked_sleep() -> String {
  "sleep 3"
  <> int.to_string(1 + int.random(8))
  <> "."
  <> int.to_string(100_000 + int.random(899_999))
}

fn count(marker: String) -> Int {
  list.length(testing.os_processes_matching(marker))
}

fn gone(marker: String) -> Bool {
  testing.eventually(within: 3000, check: fn() { count(marker) == 0 })
}

// (The shell whose script holds the marker matches too, so count only
// that something does.)
fn running(marker: String) -> Bool {
  testing.eventually(within: 3000, check: fn() { count(marker) > 0 })
}

// ---------------------------------------------------------------- lines

pub fn echo_round_trip_test() {
  let assert Ok(cat) = child.new("cat", []) |> child.start
  assert child.send_line(cat, "hello")
  assert child.receive(cat, 1000) == Ok(child.Line("hello"))
  assert child.send_line(cat, "héllo wörld ✓")
  assert child.send_line(cat, "two")
  assert child.receive(cat, 1000) == Ok(child.Line("héllo wörld ✓"))
  assert child.receive(cat, 1000) == Ok(child.Line("two"))
  child.stop(cat)
  assert !child.send_line(cat, "gone")
}

// A line longer than the port's own limit arrives whole, and so does a
// last line with no newline.
pub fn long_lines_are_joined_test() {
  let assert Ok(long) =
    sh("head -c 200000 /dev/zero | tr '\\0' a; echo; printf 'x\\r\\ny'")
    |> child.start
  let assert Ok(child.Line(line)) = child.receive(long, 2000)
  assert string.length(line) == 200_000
  assert line == string.repeat("a", 200_000)
  assert child.receive(long, 1000) == Ok(child.Line("x"))
  assert child.receive(long, 1000) == Ok(child.Line("y"))
  assert child.receive(long, 1000) == Ok(child.Exited(0))
}

pub fn exit_status_test() {
  let assert Ok(three) =
    sh("read line; echo \"got $line\"; exit 3") |> child.start
  assert child.send_line(three, "it")
  assert child.receive(three, 1000) == Ok(child.Line("got it"))
  assert child.receive(three, 1000) == Ok(child.Exited(3))
  assert !child.send_line(three, "more")
  // Stopping a program that has exited is harmless.
  child.stop(three)
}

pub fn selector_test() {
  let assert Ok(cat) = child.new("cat", []) |> child.start
  let other = process.new_subject()
  let selector =
    process.new_selector()
    |> process.select_map(other, fn(n) { Error(n) })
    |> child.select(cat, Ok)
  process.send(other, 7)
  assert process.selector_receive(selector, 1000) == Ok(Error(7))
  child.send_line(cat, "hi")
  assert process.selector_receive(selector, 1000) == Ok(Ok(child.Line("hi")))
  child.stop(cat)
}

pub fn env_cwd_and_stderr_test() {
  let dir = testing.temp_dir("process-stderr")
  let script = "echo \"$GREETING from $(basename \"$PWD\")\"; echo oops >&2"
  let assert Ok(to_file) =
    sh(script)
    |> child.cwd(dir)
    |> child.env("GREETING", "hi")
    |> child.stderr(child.ToFile("err.txt"))
    |> child.start
  let name = string.split(dir, "/") |> list.last
  let assert Ok(name) = name
  assert child.receive(to_file, 1000) == Ok(child.Line("hi from " <> name))
  assert child.receive(to_file, 1000) == Ok(child.Exited(0))
  let assert Ok(err) = command.new("cat", [dir <> "/err.txt"]) |> command.run
  assert err.stdout == "oops\n"

  let assert Ok(merged) =
    sh("echo out; echo oops >&2; sleep 0.1")
    |> child.stderr(child.ToStdout)
    |> child.start
  let assert Ok(child.Line(a)) = child.receive(merged, 1000)
  let assert Ok(child.Line(b)) = child.receive(merged, 1000)
  assert list.sort([a, b], string.compare) == ["oops", "out"]

  let assert Ok(quiet) =
    sh("echo oops >&2; echo out") |> child.stderr(child.Discard) |> child.start
  assert child.receive(quiet, 1000) == Ok(child.Line("out"))
}

pub fn start_errors_test() {
  assert child.new("no-such-program-31415", []) |> child.start
    == Error(child.NotFound("no-such-program-31415"))
  assert child.new("cat", []) |> child.cwd("/no/such/dir") |> child.start
    == Error(child.NoSuchDirectory("/no/such/dir"))
}

// ---------------------------------------------------------------- stopping

// `stop` kills the program and everything under it, and the program leads
// its own process group.
pub fn stop_kills_the_tree_test() {
  let marker = marked_sleep()
  let assert Ok(tree) = sh(marker <> " & " <> marker) |> child.start
  assert running(marker)
  let assert Ok(pgid) =
    command.new("ps", ["-o", "pgid=", "-p", int.to_string(child.os_pid(tree))])
    |> command.run
  assert string.trim(pgid.stdout) == int.to_string(child.os_pid(tree))
  child.stop(tree)
  assert gone(marker)
  assert !child.send_line(tree, "gone")
}

// A child the program left behind (its parent exited, so it is no longer
// under the program) is still in the program's group, and is killed too.
pub fn stop_kills_children_left_behind_test() {
  let marker = marked_sleep()
  let assert Ok(left) =
    sh("(" <> marker <> " &); echo ready; cat") |> child.start
  assert child.receive(left, 2000) == Ok(child.Line("ready"))
  assert running(marker)
  child.stop(left)
  assert gone(marker)
}

// The program goes when its owner does, whatever the reason.
pub fn owner_dying_kills_the_program_test() {
  let marker = marked_sleep()
  let owner =
    process.spawn_unlinked(fn() {
      let assert Ok(_) = sh(marker <> " & " <> marker) |> child.start
      process.sleep(60_000)
    })
  assert running(marker)
  testing.kill_and_wait(owner)
  assert gone(marker)
}

// Stopping the work that owns a program kills it, with its tree, before the
// stop returns.
pub fn cancel_of_the_owning_work_kills_it_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, fn(total, n) { total + n })
  let marker = marked_sleep()
  let up = process.new_subject()
  let work =
    waggle.background(run, fn() {
      let assert Ok(_) = sh("(" <> marker <> " &); " <> marker) |> child.start
      process.send(up, Nil)
      process.sleep(60_000)
      1
    })
  let assert Ok(Nil) = process.receive(up, 2000)
  assert running(marker)
  waggle.stop(work)
  assert count(marker) == 0
  assert waggle.snapshot(run) == Ok(0)
}

// The work's timeout does the same.
pub fn work_timeout_kills_it_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, fn(total, n) { total + n })
  let marker = marked_sleep()
  let work =
    waggle.background_with(
      run,
      fn() {
        let assert Ok(_) = sh(marker <> " & " <> marker) |> child.start
        process.sleep(60_000)
        1
      },
      waggle.options() |> waggle.timeout(300),
    )
  assert running(marker)
  assert waggle.await(work, 3000) == Ok(Nil)
  assert count(marker) == 0
}

// ---------------------------------------------------------------- a coach

type Coaching {
  Opened
  Said(String)
  Closed(status: Int)
}

type Turn {
  Turn(String)
  Bye
}

type Heard {
  Told(Turn)
  Heard(child.Message)
}

fn coach_apply(said: List(Coaching), event: Coaching) -> List(Coaching) {
  list.append(said, [event])
}

/// What a chat with a model CLI looks like on waggle: a worker owns the
/// program, takes turns from its inbox, writes each to the program, and
/// emits each reply as an event, so the run's log holds the chat.
fn coach(turns, emit, marker) -> Coaching {
  let script =
    "trap 'exit 0' TERM; "
    <> marker
    <> " & while IFS= read -r line; do echo \"re: $line\"; done"
  let assert Ok(cli) = sh(script) |> child.start
  let assert Ok(_) = emit(Opened)
  let selector =
    process.new_selector()
    |> process.select_map(turns, Told)
    |> child.select(cli, Heard)
  coach_loop(cli, selector, emit)
}

fn coach_loop(cli, selector, emit) -> Coaching {
  case process.selector_receive_forever(selector) {
    Told(Turn(text)) -> {
      child.send_line(cli, text)
      coach_loop(cli, selector, emit)
    }
    Told(Bye) -> {
      child.stop(cli)
      Closed(-1)
    }
    Heard(child.Line(reply)) -> {
      let assert Ok(_) = emit(Said(reply))
      coach_loop(cli, selector, emit)
    }
    Heard(child.Exited(status)) -> Closed(status)
  }
}

pub fn coach_like_worker_test() {
  let assert Ok(logs) = waggle.start_logs()
  let assert Ok(bees) = hive.new(logs, fn(_) { [] }, coach_apply) |> hive.start
  let assert Ok(run) = hive.wake(bees, "question-1")
  let marker = marked_sleep()
  let coaching =
    waggle.start_worker(
      run,
      fn(turns, emit) { coach(turns, emit, marker) },
      waggle.options() |> waggle.reply_timeout(5000),
    )
  waggle.send(coaching, Turn("How do I start?"))
  waggle.send(coaching, Turn("And then?"))
  assert testing.eventually(within: 2000, check: fn() {
    hive.get(bees, "question-1")
    == Ok([Opened, Said("re: How do I start?"), Said("re: And then?")])
  })
  assert running(marker)

  // The run crashes: the chat carries on, onto the run that replaced it.
  testing.kill_and_wait(waggle.pid(run))
  waggle.send(coaching, Turn("Still there?"))
  assert testing.eventually(within: 2000, check: fn() {
    case hive.get(bees, "question-1") {
      Ok(said) -> list.last(said) == Ok(Said("re: Still there?"))
      Error(_) -> False
    }
  })

  // Closing the question stops the worker and its program.
  hive.cancel(bees, "question-1")
  assert count(marker) == 0
  let assert Ok(said) = hive.get(bees, "question-1")
  assert list.length(said) == 4
}

// A worker that says bye closes the program itself, and its result is the
// last event.
pub fn coach_closes_on_bye_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, [], coach_apply)
  let marker = marked_sleep()
  let coaching =
    waggle.start_worker(
      run,
      fn(turns, emit) { coach(turns, emit, marker) },
      waggle.options(),
    )
  waggle.send(coaching, Turn("hi"))
  waggle.send(coaching, Bye)
  assert waggle.await(waggle.work(coaching), 3000) == Ok(Nil)
  assert count(marker) == 0
  let assert Ok(said) = waggle.snapshot(run)
  assert list.last(said) == Ok(Closed(-1))
}
