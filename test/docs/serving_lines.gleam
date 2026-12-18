//// The first sample of docs/serving-lines.md, compiled by `gleam test`;
//// docs_test checks each one is here. serving_lines_test runs it.

import gleam/int
import waggle/serve

pub fn main() {
  serve.new(0, fn(count, line) {
    case line {
      "quit" -> #(count, serve.Stop)
      _ -> {
        serve.write_line("got " <> line)
        #(count + 1, serve.Continue)
      }
    }
  })
  |> serve.ready("{\"type\":\"ready\"}")
  |> serve.on_stop(fn(count, _ending) {
    serve.log("handled " <> int.to_string(count) <> " lines")
    0
  })
  |> serve.run
}
