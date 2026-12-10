import gleam/erlang/process
import gleam/int
import waggle
import waggle/disk

fn path(name: String) -> String {
  "build/waggle-test/"
  <> name
  <> "-"
  <> int.to_string(int.random(1_000_000_000))
}

type Event {
  Asked(question: String)
  Answered(same: Bool, confidence: Float)
}

fn count(state: #(Int, Int), event: Event) -> #(Int, Int) {
  case event {
    Asked(_) -> #(state.0 + 1, state.1)
    Answered(..) -> #(state.0, state.1 + 1)
  }
}

// The events in a file outlive the run that wrote them, custom types and all.
pub fn file_log_survives_a_killed_run_test() {
  let log = disk.log(path("run") <> ".log")
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(run) = waggle.start(log, #(0, 0), count)
    process.send(handoff, run)
    process.sleep(10_000)
  })
  let assert Ok(run) = process.receive(handoff, 1000)
  waggle.append(run, Asked("same company?"))
  waggle.append(run, Answered(same: True, confidence: 0.91))
  let _ = waggle.snapshot(run)
  process.kill(waggle.pid(run))

  let assert Ok(restarted) = waggle.start(log, #(0, 0), count)
  assert waggle.snapshot(restarted) == #(1, 1)
  assert log.read()
    == [Asked("same company?"), Answered(same: True, confidence: 0.91)]
}

// A file that doesn't exist yet is an empty log.
pub fn missing_file_is_an_empty_log_test() {
  let log: waggle.Log(Event) = disk.log(path("missing") <> ".log")
  assert log.read() == []
}
