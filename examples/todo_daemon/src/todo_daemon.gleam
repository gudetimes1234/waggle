//// A to-do daemon on waggle: one JSON request per line on stdin, one JSON
//// reply per line on stdout. Each list is a run in a hive, logged as JSON
//// under ./data. A projection keeps ./data/summary.json up to date from
//// every list, and a worker per list sorts it by running `sort`. See the
//// README for a session to try.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json.{type Json}
import gleam/list
import gleam/result
import gleam/string
import simplifile
import waggle
import waggle/command
import waggle/disk
import waggle/hive
import waggle/serve

/// Where the lists' logs and the summary are kept.
const dir = "data"

/// Everything that can happen to a list.
pub type Event {
  Added(item: String)
  Done(item: String)
  Sorted(items: List(String))
}

/// A list: the items still open, in order, and how many are done.
pub type Checklist {
  Checklist(open: List(String), done: Int)
}

/// How one event changes a list. Pure, so a replay of the log gives back
/// the same list.
pub fn apply(checklist: Checklist, event: Event) -> Checklist {
  case event {
    Added(item) ->
      Checklist(..checklist, open: list.append(checklist.open, [item]))
    Done(item) -> {
      let open = list.filter(checklist.open, fn(open) { open != item })
      let done = list.length(checklist.open) - list.length(open)
      Checklist(open:, done: checklist.done + done)
    }
    // An item added while `sort` ran goes after the sorted ones.
    Sorted(items) -> {
      let newer =
        list.filter(checklist.open, fn(i) { !list.contains(items, i) })
      Checklist(..checklist, open: list.append(items, newer))
    }
  }
}

fn event_to_json(event: Event) -> Json {
  case event {
    Added(item) -> tagged("added", [#("item", json.string(item))])
    Done(item) -> tagged("done", [#("item", json.string(item))])
    Sorted(items) ->
      tagged("sorted", [#("items", json.array(items, json.string))])
  }
}

/// `{"type": kind, ..fields}`, the shape of every event and every reply.
fn tagged(kind: String, fields: List(#(String, Json))) -> Json {
  json.object([#("type", json.string(kind)), ..fields])
}

fn event_decoder() -> decode.Decoder(Event) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "added" ->
      decode.field("item", decode.string, fn(i) { decode.success(Added(i)) })
    "done" ->
      decode.field("item", decode.string, fn(i) { decode.success(Done(i)) })
    "sorted" ->
      decode.field("items", decode.list(decode.string), fn(items) {
        decode.success(Sorted(items))
      })
    _ -> decode.failure(Added(""), "Event")
  }
}

type Request {
  Add(list: String, item: String)
  Finish(list: String, item: String)
  Show(list: String)
  Sort(list: String)
  Summary
  Quit
}

fn request_decoder() -> decode.Decoder(Request) {
  use op <- decode.field("op", decode.string)
  let list = decode.field("list", decode.string, decode.success)
  let item = decode.field("item", decode.string, decode.success)
  case op {
    "add" -> decode.then(list, fn(l) { decode.map(item, Add(l, _)) })
    "done" -> decode.then(list, fn(l) { decode.map(item, Finish(l, _)) })
    "show" -> decode.map(list, Show)
    "sort" -> decode.map(list, Sort)
    "summary" -> decode.success(Summary)
    "quit" -> decode.success(Quit)
    _ -> decode.failure(Quit, "op")
  }
}

// ---------------------------------------------------------------- the daemon

/// A message for a list's sorter: the items to sort, and where to send
/// the list once the sorted order is in its log.
type SortJob {
  SortJob(items: List(String), reply: Subject(Result(Checklist, String)))
}

type Daemon {
  Daemon(
    lists: hive.Hive(String, Checklist, Event),
    summary: hive.Projection(Dict(String, Checklist)),
    sorters: Dict(String, waggle.Worker(SortJob)),
  )
}

pub fn main() -> Nil {
  // OTP's reports go to stderr before the hive can print any on stdout.
  serve.setup()
  case start() {
    Error(why) -> {
      serve.log("todo_daemon couldn't start: " <> why)
      serve.halt(1)
    }
    Ok(daemon) ->
      serve.new(daemon, handle)
      |> serve.ready(json.to_string(tagged("ready", [])))
      |> serve.on_stop(fn(daemon, _ending) {
        // Stops the sorters (and any `sort` still running), then the runs.
        hive.stop(daemon.lists)
        0
      })
      |> serve.run
  }
}

fn start() -> Result(Daemon, String) {
  let logs = disk.logs_with(dir, disk.json(event_to_json, event_decoder()))
  use lists <- result.try(
    hive.new(logs, fn(_list) { Checklist(open: [], done: 0) }, apply)
    |> hive.start
    |> result.map_error(waggle.describe_error),
  )
  use summary <- result.try(
    hive.project(
      lists,
      ids: fn() { disk.ids(dir) },
      init: dict.new(),
      handle: fn(summary, list, _logged, checklist) {
        let summary = dict.insert(summary, list, checklist)
        // The whole file each time, so a restart that reads every log
        // again just writes it again.
        let text = json.to_string(summary_json(summary))
        let _ = simplifile.write(dir <> "/summary.json", text)
        summary
      },
    )
    |> result.map_error(waggle.describe_error),
  )
  Ok(Daemon(lists:, summary:, sorters: dict.new()))
}

fn handle(daemon: Daemon, line: String) -> #(Daemon, serve.Next) {
  case json.parse(line, request_decoder()) {
    Ok(Quit) -> #(daemon, serve.Stop)
    Ok(Sort(list)) -> {
      let #(daemon, sorted) = sort(daemon, list)
      reply_list(list, sorted)
      #(daemon, serve.Continue)
    }
    request -> {
      case request {
        Ok(Add(list, item)) ->
          reply_list(list, hive.append(daemon.lists, list, Added(item)) |> why)
        Ok(Finish(list, item)) ->
          reply_list(list, hive.append(daemon.lists, list, Done(item)) |> why)
        Ok(Show(list)) -> reply_list(list, hive.get(daemon.lists, list) |> why)
        Ok(_) ->
          case hive.caught_up(daemon.summary, 5000) {
            Ok(summary) -> reply(summary_json(summary))
            Error(error) -> reply_error(waggle.describe_error(error))
          }
        Error(_) -> reply_error("not a request: " <> line)
      }
      #(daemon, serve.Continue)
    }
  }
}

/// Hand the list's items to its sorter, starting one if it has none, and
/// wait for the sorted list.
fn sort(daemon: Daemon, list: String) -> #(Daemon, Result(Checklist, String)) {
  let reply = process.new_subject()
  let sent = {
    use run <- result.try(hive.wake(daemon.lists, list))
    use checklist <- result.map(waggle.snapshot(run))
    let sorter =
      dict.get(daemon.sorters, list)
      |> result.lazy_unwrap(fn() {
        waggle.start_worker(run, sorter, waggle.options())
      })
    waggle.send(sorter, SortJob(items: checklist.open, reply:))
    sorter
  }
  case sent {
    Error(error) -> #(daemon, Error(waggle.describe_error(error)))
    Ok(sorter) ->
      case process.receive(reply, 10_000) {
        Ok(sorted) -> {
          let sorters = dict.insert(daemon.sorters, list, sorter)
          #(Daemon(..daemon, sorters:), sorted)
        }
        // A sorter that doesn't answer is stopped; the next sort starts
        // another.
        Error(Nil) -> {
          waggle.stop(waggle.work(sorter))
          let sorters = dict.delete(daemon.sorters, list)
          #(Daemon(..daemon, sorters:), Error("sort didn't answer"))
        }
      }
  }
}

/// A list's sorter: a worker that takes one job at a time, runs `sort`,
/// and emits the sorted order as an event. Stopping it (`hive.stop`, or a
/// crash) kills a `sort` still running.
fn sorter(
  jobs: Subject(SortJob),
  emit: fn(Event) -> Result(Checklist, waggle.RunError),
) -> Event {
  let SortJob(items:, reply:) = process.receive_forever(jobs)
  let output =
    command.new("sort", [])
    |> command.stdin(command.FromString(string.join(items, "\n") <> "\n"))
    |> command.timeout(5000)
    |> command.run
  let sorted = case output {
    Ok(command.Output(exit_code: 0, stdout:, ..)) -> {
      let lines = string.split(stdout, "\n") |> list.filter(fn(l) { l != "" })
      emit(Sorted(lines)) |> result.map_error(waggle.describe_error)
    }
    Ok(command.Output(stderr:, ..)) -> Error("sort failed: " <> stderr)
    Error(error) -> Error(command.describe_error(error))
  }
  process.send(reply, sorted)
  sorter(jobs, emit)
}

fn why(result: Result(a, waggle.RunError)) -> Result(a, String) {
  result.map_error(result, waggle.describe_error)
}

fn reply(line: Json) -> Nil {
  serve.write_line(json.to_string(line))
}

fn reply_list(list: String, result: Result(Checklist, String)) -> Nil {
  case result {
    Ok(checklist) ->
      reply(
        tagged("list", [
          #("list", json.string(list)),
          #("open", json.array(checklist.open, json.string)),
          #("done", json.int(checklist.done)),
        ]),
      )
    Error(why) -> reply_error(why)
  }
}

fn reply_error(message: String) -> Nil {
  reply(tagged("error", [#("message", json.string(message))]))
}

/// `{"type":"summary","lists":{"shop":{"open":2,"done":1}}}`, by name.
fn summary_json(summary: Dict(String, Checklist)) -> Json {
  let lists =
    dict.to_list(summary)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(pair) {
      let #(name, checklist) = pair
      let counts = [
        #("open", json.int(list.length(checklist.open))),
        #("done", json.int(checklist.done)),
      ]
      #(name, json.object(counts))
    })
  tagged("summary", [#("lists", json.object(lists))])
}
