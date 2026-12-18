//// waggle/command against real programs: sh, cat, printf, sleep.

import gleam/erlang/process
import gleam/int
import gleam/string
import waggle
import waggle/command.{
  CannotReadStdin, Closed, FromFile, FromString, NoSuchDirectory, NotFound,
  Output, TimedOut,
}
import waggle/testing

fn sh(script: String) -> command.Command {
  command.new("/bin/sh", ["-c", script])
}

fn exists(path: String) -> Bool {
  let assert Ok(out) = command.new("test", ["-e", path]) |> command.run
  out.exit_code == 0
}

/// A `sleep` with a length no other test or program uses, so
/// `os_processes_matching` finds only the ones this test started.
fn marked_sleep() -> String {
  "sleep 3"
  <> int.to_string(1 + int.random(8))
  <> "."
  <> int.to_string(100_000 + int.random(899_999))
}

fn gone(marker: String) -> Bool {
  testing.eventually(within: 3000, check: fn() {
    testing.os_processes_matching(marker) == []
  })
}

fn started(marker: String) -> Bool {
  testing.eventually(within: 3000, check: fn() {
    testing.os_processes_matching(marker) != []
  })
}

// ---------------------------------------------------------------- stdin

pub fn stdin_from_string_test() {
  let assert Ok(out) =
    command.new("cat", [])
    |> command.stdin(FromString("héllo\nwörld ✓"))
    |> command.run
  assert out == Output(exit_code: 0, stdout: "héllo\nwörld ✓", stderr: "")
}

pub fn stdin_from_file_test() {
  let dir = testing.temp_dir("command-stdin-file")
  let assert Ok(Output(exit_code: 0, ..)) =
    command.new("/bin/sh", ["-c", "printf '%s' \"$1\" > turn.txt", "sh", "a\nb"])
    |> command.cwd(dir)
    |> command.run
  // The path is relative to the command's cwd.
  let assert Ok(out) =
    command.new("wc", ["-l"])
    |> command.cwd(dir)
    |> command.stdin(FromFile("turn.txt"))
    |> command.run
  assert string.trim(out.stdout) == "1"
  let assert Ok(out) =
    command.new("cat", [])
    |> command.stdin(FromFile(dir <> "/turn.txt"))
    |> command.run
  assert out.stdout == "a\nb"
}

// Closed stdin is empty: `cat` ends at once instead of waiting, and never
// reads the VM's own stdin.
pub fn closed_stdin_test() {
  let assert Ok(out) =
    command.new("cat", [])
    |> command.stdin(Closed)
    |> command.timeout(5000)
    |> command.run
  assert out == Output(0, "", "")
}

pub fn large_stdin_and_output_test() {
  let big = string.repeat("0123456789", 200_000)
  let assert Ok(out) =
    command.new("cat", []) |> command.stdin(FromString(big)) |> command.run
  assert string.length(out.stdout) == 2_000_000
  assert out.stdout == big
  let assert Ok(out) =
    sh("i=0; while [ $i -lt 20 ]; do cat; i=$((i+1)); done")
    |> command.stdin(FromString(big))
    |> command.run
  // cat reads all of stdin the first time; the rest see its end.
  assert string.length(out.stdout) == 2_000_000
  let assert Ok(out) = sh("yes line | head -n 300000") |> command.run
  assert string.length(out.stdout) == 300_000 * 5
}

// ---------------------------------------------------------------- results

// A non-zero exit is an Output, with stdout and stderr kept apart.
pub fn non_zero_exit_test() {
  let assert Ok(out) = sh("echo out; echo err >&2; exit 3") |> command.run
  assert out == Output(exit_code: 3, stdout: "out\n", stderr: "err\n")
}

// Arguments reach the program as they are: no shell reads them.
pub fn arguments_are_not_shell_text_test() {
  let args = ["a b", "$HOME", "; echo hacked", "it's", "\"q\"", "*", "`id`"]
  let assert Ok(out) = command.new("printf", ["%s\n", ..args]) |> command.run
  assert out.stdout == string.join(args, "\n") <> "\n"
}

pub fn cwd_test() {
  let dir = testing.temp_dir("command-cwd")
  let assert Ok(out) = command.new("pwd", []) |> command.cwd(dir) |> command.run
  // macOS may add /private in front of a temp path.
  assert string.ends_with(string.trim(out.stdout), dir)
}

pub fn typed_errors_test() {
  assert command.new("no-such-program-waggle", []) |> command.run
    == Error(NotFound("no-such-program-waggle"))
  assert command.new("./nope.sh", []) |> command.run
    == Error(NotFound("./nope.sh"))
  assert command.new("true", []) |> command.cwd("/no/such/dir") |> command.run
    == Error(NoSuchDirectory("/no/such/dir"))
  assert command.new("cat", [])
    |> command.stdin(FromFile("/no/such/file"))
    |> command.run
    == Error(CannotReadStdin("/no/such/file"))
}

// ---------------------------------------------------------------- killing

// On timeout the program and everything it started are killed: a shell
// with a sleep in the background and one in the foreground leaves nothing.
pub fn timeout_kills_the_tree_test() {
  let marker = marked_sleep()
  let assert Error(TimedOut(after: 300, stdout:, ..)) =
    sh("echo started; " <> marker <> " & " <> marker)
    |> command.timeout(300)
    |> command.run
  assert stdout == "started\n"
  assert gone(marker)
}

// Work that is cancelled kills the command it is running, with its tree,
// and removes the temp folder it made.
pub fn cancel_kills_the_command_and_its_folder_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, fn(total, n) { total + n })
  let marker = marked_sleep()
  let dirs = process.new_subject()
  let _ =
    waggle.background_with(
      run,
      fn() {
        let assert Ok(dir) = command.temp_dir()
        process.send(dirs, dir)
        let _ = sh(marker <> " & " <> marker) |> command.cwd(dir) |> command.run
        1
      },
      waggle.options(),
    )
  let assert Ok(dir) = process.receive(dirs, 5000)
  assert exists(dir)
  assert started(marker)
  waggle.cancel(run)
  assert gone(marker)
  assert testing.eventually(within: 3000, check: fn() { !exists(dir) })
  assert waggle.snapshot(run) == Ok(0)
}

// The work's own timeout does the same.
pub fn work_timeout_kills_the_command_test() {
  let assert Ok(log) = waggle.start_log()
  let assert Ok(run) = waggle.start(log, 0, fn(total, n) { total + n })
  let marker = marked_sleep()
  let _ =
    waggle.background_with(
      run,
      fn() {
        let _ = sh(marker <> " & " <> marker) |> command.run
        1
      },
      waggle.options() |> waggle.timeout(300),
    )
  assert started(marker)
  assert gone(marker)
  assert waggle.snapshot(run) == Ok(0)
}

// Outside work too: if the process running the command dies, the command
// and its tree are killed.
pub fn caller_dying_kills_the_command_test() {
  let marker = marked_sleep()
  let caller =
    process.spawn_unlinked(fn() { sh(marker <> " & " <> marker) |> command.run })
  assert started(marker)
  testing.kill_and_wait(caller)
  assert gone(marker)
}

// ---------------------------------------------------------------- folders

pub fn with_temp_dir_test() {
  let assert Ok(dir) =
    command.with_temp_dir(fn(dir) {
      assert exists(dir)
      dir
    })
  assert !exists(dir)
}

pub fn temp_dir_lasts_as_long_as_its_process_test() {
  let dirs = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let assert Ok(a) = command.temp_dir()
      let assert Ok(b) = command.temp_dir()
      process.send(dirs, #(a, b))
      process.sleep(60_000)
    })
  let assert Ok(#(a, b)) = process.receive(dirs, 5000)
  assert a != b
  assert exists(a) && exists(b)
  testing.kill_and_wait(pid)
  assert testing.eventually(within: 3000, check: fn() {
    !exists(a) && !exists(b)
  })
}
