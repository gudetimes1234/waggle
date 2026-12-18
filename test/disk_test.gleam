import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import waggle.{Logged}
import waggle/disk
import waggle/hive

fn dir(name: String) -> String {
  "build/waggle-test/"
  <> name
  <> "-"
  <> int.to_string(int.random(1_000_000_000))
}

fn path(name: String) -> String {
  dir(name) <> ".log"
}

// The same names as the type the 0.2 fixture was written with
// (test/fixtures/v2_terms.log), so its terms read back as this type.
pub type Event {
  Asked(question: String)
  Answered(same: Bool, confidence: Float)
}

fn count(state: #(Int, Int), event: Event) -> #(Int, Int) {
  case event {
    Asked(_) -> #(state.0 + 1, state.1)
    Answered(..) -> #(state.0, state.1 + 1)
  }
}

fn events_of(log: waggle.Log(event)) -> List(event) {
  let assert Ok(events) = waggle.read(log)
  list.map(events, fn(logged) { logged.event })
}

// The events in a file outlive the run that wrote them, custom types and all.
pub fn file_log_survives_a_killed_run_test() {
  let log = disk.log(path("run"))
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
  assert waggle.snapshot(restarted) == Ok(#(1, 1))
  assert events_of(log)
    == [Asked("same company?"), Answered(same: True, confidence: 0.91)]
}

// The envelope is stored and read back: id, time and place in the log.
pub fn envelope_is_kept_test() {
  let log = disk.log(path("envelope"))
  let assert Ok(run) = waggle.start(log, #(0, 0), count)
  let before = now_ms()
  let assert Ok(_) = waggle.append_with_id(run, "q-1", Asked("a?"), 1000)
  let assert Ok(_) = waggle.append_confirmed(run, Asked("b?"), 1000)
  let assert Ok([first, second]) = waggle.read(log)
  assert first.id == "q-1"
  assert first.n == 1
  assert first.at >= before && first.at <= now_ms()
  assert second.n == 2
  assert second.id != "" && second.id != "q-1"
}

@external(erlang, "waggle_ffi", "now_ms")
fn now_ms() -> Int

// A file that doesn't exist yet is an empty log.
pub fn missing_file_is_an_empty_log_test() {
  let log: waggle.Log(Event) = disk.log(path("missing"))
  assert waggle.read(log) == Ok([])
}

// ---------------------------------------------------------------- damage

fn three_events(file: String) -> waggle.Log(Int) {
  let log = disk.log(file)
  let assert Ok(run) = waggle.start(log, 0, fn(a, b) { a + b })
  let assert Ok(_) = waggle.append_with_id(run, "a", 1, 1000)
  let assert Ok(_) = waggle.append_with_id(run, "b", 2, 1000)
  let assert Ok(_) = waggle.append_with_id(run, "c", 4, 1000)
  log
}

// A write cut short at the end (the machine stopped mid-write) is left out,
// and the run carries on after it: its next event reads back too.
pub fn torn_frame_at_the_end_is_left_out_test() {
  let file = path("torn")
  let log = three_events(file)
  // Half a frame: a length that promises more bytes than follow.
  append_bytes(file, <<0, 0, 0, 40, "wgl3":utf8, 1, 2, 3>>)
  assert events_of(log) == [1, 2, 4]

  // A run appends after the torn bytes; they are skipped, nothing else is.
  let assert Ok(run) = waggle.start(log, 0, fn(a, b) { a + b })
  assert waggle.snapshot(run) == Ok(7)
  let assert Ok(15) = waggle.append_with_id(run, "d", 8, 1000)
  let assert Ok(contents) = waggle.read_contents(log)
  assert list.map(contents.events, fn(l) { #(l.id, l.n, l.event) })
    == [#("a", 1, 1), #("b", 2, 2), #("c", 3, 4), #("d", 4, 8)]
  let assert [waggle.Skipped(id: "", n: 0, ..)] = contents.skipped

  let assert Ok(again) = waggle.start(log, 0, fn(a, b) { a + b })
  assert waggle.snapshot(again) == Ok(15)
}

// A damaged byte inside a frame: the checksum catches it, that frame is
// skipped, and the frames after it read back.
pub fn damaged_frame_is_skipped_test() {
  let file = path("damaged")
  let log = three_events(file)
  let assert Ok(bytes) = read_bytes(file)
  // Flip a byte in the middle of the second frame's event.
  let frame = bit_array.byte_size(bytes) / 3
  let at = frame + frame - 3
  let assert Ok(before) = bit_array.slice(bytes, 0, at)
  let assert Ok(<<byte>>) = bit_array.slice(bytes, at, 1)
  let assert Ok(after) =
    bit_array.slice(bytes, at + 1, bit_array.byte_size(bytes) - at - 1)
  write_bytes(
    file,
    bit_array.concat([before, <<{ { byte + 1 } % 256 }>>, after]),
  )

  let assert Ok(contents) = waggle.read_contents(log)
  assert list.map(contents.events, fn(l) { l.id }) == ["a", "c"]
  assert list.length(contents.skipped) == 1
  // A run on it starts, and carries on after the last good event.
  let assert Ok(run) = waggle.start(log, 0, fn(a, b) { a + b })
  assert waggle.snapshot(run) == Ok(5)
  assert waggle.n(run) == Ok(3)
}

// A damaged length in the middle: reading finds the next good frame.
pub fn damaged_length_is_skipped_test() {
  let file = path("length")
  let log = three_events(file)
  let assert Ok(bytes) = read_bytes(file)
  let frame = bit_array.byte_size(bytes) / 3
  let assert Ok(head) = bit_array.slice(bytes, 0, frame)
  let assert Ok(tail) =
    bit_array.slice(bytes, frame + 4, bit_array.byte_size(bytes) - frame - 4)
  // The second frame's length now claims far more than the file holds.
  write_bytes(file, bit_array.concat([head, <<0, 255, 255, 255>>, tail]))
  assert list.map(result.unwrap(waggle.read(log), []), fn(l) { l.id })
    == ["a", "c"]
}

// Garbage is never a crash, whatever it holds.
pub fn garbage_file_reads_without_crashing_test() {
  list.each(upto(1, 50), fn(i) {
    let file = path("garbage")
    write_bytes(file, random_bytes(i * 7))
    let log: waggle.Log(Int) = disk.log(file)
    let assert Ok(_) = waggle.read_contents(log)
  })
}

fn random_bytes(size: Int) -> BitArray {
  upto(1, size)
  |> list.map(fn(_) { <<{ int.random(256) }>> })
  |> bit_array.concat
}

// ---------------------------------------------------------------- 0.2 logs

// A file written by waggle 0.2 (bare `term_to_binary` frames) replays with
// the default codec: no envelope, so `id` is "" and `n` is its place.
pub fn legacy_terms_log_replays_test() {
  let file = copy_fixture("v2_terms.log")
  let log = disk.log(file)
  let assert Ok(events) = waggle.read(log)
  assert list.map(events, fn(l) { #(l.id, l.at, l.n, l.event) })
    == [
      #("", 0, 1, Asked("same company?")),
      #("", 0, 2, Answered(same: True, confidence: 0.91)),
      #("", 0, 3, Asked("again?")),
    ]

  // A 0.3 run appends to it, and the file reads back whole.
  let assert Ok(run) = waggle.start(log, #(0, 0), count)
  assert waggle.snapshot(run) == Ok(#(2, 1))
  let assert Ok(#(3, 1)) = waggle.append_confirmed(run, Asked("new"), 1000)
  let assert Ok(again) = waggle.start(log, #(0, 0), count)
  assert waggle.snapshot(again) == Ok(#(3, 1))
  let assert Ok(events) = waggle.read(log)
  let assert Ok(Logged(n: 4, event: Asked("new"), ..)) = list.last(events)
}

// coachd's 0.2 logs hold each event as its JSON text, with its own id and
// time, and one event twice (an append retried after a crash). `legacy`
// reads them into a JSON-coded event type; the repeat is dropped on replay.
pub type Move {
  Add(amount: Int)
  Retired
}

fn move_to_json(move: Move) -> json.Json {
  case move {
    Add(amount) ->
      json.object([#("type", json.string("add")), #("amount", json.int(amount))])
    Retired -> json.object([#("type", json.string("retired"))])
  }
}

fn move_decoder() -> decode.Decoder(Move) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "add" -> {
      use amount <- decode.field("amount", decode.int)
      decode.success(Add(amount))
    }
    "retired" -> decode.success(Retired)
    _ -> decode.failure(Retired, "Move")
  }
}

// A newer version of the type, which has lost `Retired`.
fn add_only_decoder() -> decode.Decoder(Move) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "add" -> {
      use amount <- decode.field("amount", decode.int)
      decode.success(Add(amount))
    }
    _ -> decode.failure(Retired, "Move")
  }
}

fn total(state: Int, move: Move) -> Int {
  case move {
    Add(amount) -> state + amount
    Retired -> state
  }
}

fn upgrade_v2(
  decoder: decode.Decoder(Move),
) -> fn(decode.Dynamic) -> Result(disk.Legacy(Move), String) {
  fn(old) {
    use text <- result.try(
      decode.run(old, decode.string) |> result.replace_error("not text"),
    )
    let envelope = {
      use id <- decode.field("id", decode.string)
      use at <- decode.field("at", decode.int)
      decode.success(#(id, at))
    }
    use #(id, at) <- result.try(
      json.parse(text, envelope) |> result.replace_error("no id"),
    )
    json.parse(text, decoder)
    |> result.map(fn(event) { disk.Legacy(id:, at:, event:) })
    |> result.replace_error("unknown event")
  }
}

pub fn legacy_json_log_replays_test() {
  let file = copy_fixture("v2_json.log")
  let codec =
    disk.json(move_to_json, move_decoder())
    |> disk.legacy(upgrade_v2(move_decoder()))
  let log = disk.log_with(file, codec)

  let assert Ok(events) = waggle.read(log)
  assert list.map(events, fn(l) { #(l.id, l.at, l.n, l.event) })
    == [
      #("e1", 1_700_000_000_000, 1, Add(2)),
      #("e1", 1_700_000_000_000, 2, Add(2)),
      #("e2", 1_700_000_001_000, 3, Add(3)),
      #("e3", 1_700_000_002_000, 4, Retired),
    ]
  // The repeat counts once, as the 0.2 app's own id check made it.
  assert waggle.fold(events, 0, total) == 5

  // A run on it: same state, the old ids still count, new events continue.
  let assert Ok(run) = waggle.start(log, 0, total)
  assert waggle.snapshot(run) == Ok(5)
  let assert Ok(5) = waggle.append_with_id(run, "e2", Add(100), 1000)
  let assert Ok(15) = waggle.append_with_id(run, "e4", Add(10), 1000)
  assert waggle.n(run) == Ok(5)
  let assert Ok(again) = waggle.start(log, 0, total)
  assert waggle.snapshot(again) == Ok(15)
}

// Without `legacy`, a codec other than `terms()` skips 0.2 frames and says
// why, instead of crashing.
pub fn legacy_frames_without_a_reader_are_skipped_test() {
  let file = copy_fixture("v2_json.log")
  let log = disk.log_with(file, disk.json(move_to_json, move_decoder()))
  let assert Ok(contents) = waggle.read_contents(log)
  assert contents.events == []
  assert list.map(contents.skipped, fn(s) { s.n }) == [1, 2, 3, 4]
}

fn copy_fixture(name: String) -> String {
  let file = path("fixture")
  let assert Ok(bytes) = read_bytes("test/fixtures/" <> name)
  write_bytes(file, bytes)
  file
}

// ---------------------------------------------------------------- codecs

// The JSON codec round-trips, and an entry the codec can no longer decode
// is skipped: its id and `n` still count.
pub fn codec_unknown_events_are_skipped_test() {
  let file = path("json")
  let old = disk.log_with(file, disk.json(move_to_json, move_decoder()))
  let assert Ok(run) = waggle.start(old, 0, total)
  let assert Ok(_) = waggle.append_with_id(run, "m1", Add(2), 1000)
  let assert Ok(_) = waggle.append_with_id(run, "m2", Retired, 1000)
  let assert Ok(_) = waggle.append_with_id(run, "m3", Add(3), 1000)
  assert events_of(old) == [Add(2), Retired, Add(3)]

  // The newer type has no `Retired`.
  let new = disk.log_with(file, disk.json(move_to_json, add_only_decoder()))
  let assert Ok(contents) = waggle.read_contents(new)
  assert list.map(contents.events, fn(l) { #(l.id, l.n) })
    == [#("m1", 1), #("m3", 3)]
  let assert [waggle.Skipped(id: "m2", n: 2, ..)] = contents.skipped

  let assert Ok(run) = waggle.start(new, 0, total)
  assert waggle.snapshot(run) == Ok(5)
  // The skipped id is still a repeat.
  let assert Ok(5) = waggle.append_with_id(run, "m2", Add(100), 1000)
  let assert Ok(6) = waggle.append_with_id(run, "m4", Add(1), 1000)
  assert waggle.n(run) == Ok(4)
}

// `on_unknown(Fail)` refuses to read past an entry it can't decode, so a
// run doesn't start on it.
pub fn codec_fail_policy_test() {
  let file = path("fail")
  let old = disk.log_with(file, disk.json(move_to_json, move_decoder()))
  let assert Ok(run) = waggle.start(old, 0, total)
  let assert Ok(_) = waggle.append_with_id(run, "m1", Retired, 1000)

  let strict =
    disk.log_with(
      file,
      disk.json(move_to_json, add_only_decoder()) |> disk.on_unknown(disk.Fail),
    )
  let assert Error(waggle.Undecodable(id: "m1", n: 1, ..)) = waggle.read(strict)
  let assert Error(waggle.StartFailed(_)) = waggle.start(strict, 0, total)
}

// A codec of your own: plain text.
pub fn custom_codec_test() {
  let text =
    disk.codec(
      encode: fn(n: Int) { bit_array.from_string(int.to_string(n)) },
      decode: fn(bits) {
        bit_array.to_string(bits)
        |> result.try(int.parse)
        |> result.replace_error("not a number")
      },
    )
  let log = disk.log_with(path("text"), text)
  let assert Ok(run) = waggle.start(log, 0, fn(a, b) { a + b })
  let assert Ok(_) = waggle.append_confirmed(run, 40, 1000)
  let assert Ok(42) = waggle.append_confirmed(run, 2, 1000)
  let assert Ok(again) = waggle.start(log, 0, fn(a, b) { a + b })
  assert waggle.snapshot(again) == Ok(42)
}

// ---------------------------------------------------------------- files

// `path`, `id_of` and `ids` find the logs a hive made, any string an id.
pub fn ids_and_paths_test() {
  let runs = dir("ids")
  assert disk.ids(runs) == Ok([])
  let assert Ok(bees) =
    hive.new(disk.logs(runs), fn(_) { 0 }, fn(a, b) { a + b }) |> hive.start
  let names = ["match-42", "at://did:plc:a/post/1", "ünïcode"]
  list.each(names, fn(id) {
    let assert Ok(_) = hive.append(bees, id, 1)
  })
  write_bytes(runs <> "/notes.txt", <<"not a log":utf8>>)

  assert disk.ids(runs) == Ok(list.sort(names, string.compare))
  assert disk.path("runs", "match-42") == "runs/bWF0Y2gtNDI.log"
  assert disk.id_of("runs/bWF0Y2gtNDI.log") == Ok("match-42")
  assert disk.id_of("bWF0Y2gtNDI.log") == Ok("match-42")
  assert disk.id_of("notes.txt") == Error(Nil)
  list.each(names, fn(id) {
    assert disk.id_of(disk.path(runs, id)) == Ok(id)
  })
}

// Reading while a run writes is safe: every read is a prefix of the log.
pub fn reading_while_a_run_writes_test() {
  let file = path("busy")
  let log: waggle.Log(Int) = disk.log(file)
  let assert Ok(run) = waggle.start(log, 0, fn(a, b) { a + b })
  let writer =
    process.spawn(fn() {
      list.each(upto(1, 300), fn(i) {
        let assert Ok(_) = waggle.append_confirmed(run, i, 1000)
      })
    })
  list.each(upto(1, 100), fn(_) {
    let assert Ok(contents) = waggle.read_contents(log)
    assert contents.skipped == []
    let ns = list.map(contents.events, fn(l) { l.n })
    assert ns == upto(1, list.length(ns))
  })
  let _ = writer
  Nil
}

// ---------------------------------------------------------------- bytes

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, decode.Dynamic)

fn read_bytes(path: String) -> Result(BitArray, Nil) {
  read_file(path) |> result.replace_error(Nil)
}

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> decode.Dynamic

@external(erlang, "file", "write_file")
fn file_write(path: String, bytes: BitArray) -> decode.Dynamic

fn write_bytes(path: String, bytes: BitArray) -> Nil {
  let _ = ensure_dir(path)
  let _ = file_write(path, bytes)
  Nil
}

@external(erlang, "file", "write_file")
fn file_write_with(
  path: String,
  bytes: BitArray,
  modes: List(decode.Dynamic),
) -> decode.Dynamic

@external(erlang, "erlang", "binary_to_atom")
fn atom(name: String) -> decode.Dynamic

fn append_bytes(path: String, bytes: BitArray) -> Nil {
  let _ = file_write_with(path, bytes, [atom("append")])
  Nil
}

fn upto(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..upto(from + 1, to)]
  }
}

// A 0.2 file whose last write was cut short, then appended to by a 0.3 run:
// the old events, the new one, and nothing lost in between.
pub fn legacy_log_with_a_torn_tail_takes_new_events_test() {
  let file = copy_fixture("v2_terms.log")
  // Half a 0.2 frame.
  append_bytes(file, <<0, 0, 0, 30, 131, 104>>)
  let log = disk.log(file)
  let assert Ok(run) = waggle.start(log, #(0, 0), count)
  assert waggle.snapshot(run) == Ok(#(2, 1))
  let assert Ok(#(3, 1)) = waggle.append_with_id(run, "new", Asked("x"), 1000)

  let assert Ok(contents) = waggle.read_contents(log)
  assert list.map(contents.events, fn(l) { #(l.id, l.n) })
    == [#("", 1), #("", 2), #("", 3), #("new", 4)]
  assert list.length(contents.skipped) == 1
  let assert Ok(again) = waggle.start(log, #(0, 0), count)
  assert waggle.snapshot(again) == Ok(#(3, 1))
}
