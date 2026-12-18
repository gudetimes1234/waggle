//// The second sample of docs/serving-lines.md, compiled by `gleam test`.

import waggle/serve

pub fn main() {
  serve.setup()
  case start_daemon() {
    Error(why) -> {
      serve.log("couldn't start: " <> why)
      serve.halt(1)
    }
    Ok(daemon) ->
      serve.new(daemon, handle)
      |> serve.ready("{\"type\":\"ready\"}")
      |> serve.on_stop(fn(daemon, _ending) {
        // Write what is still owed before the VM halts.
        flush(daemon)
        0
      })
      |> serve.run
  }
}

// ---------------------------------------------------------------- stand-ins

fn start_daemon() -> Result(Int, String) {
  Ok(0)
}

fn handle(count: Int, _line: String) -> #(Int, serve.Next) {
  #(count + 1, serve.Continue)
}

fn flush(_count: Int) -> Nil {
  serve.write_line("flushed")
}
