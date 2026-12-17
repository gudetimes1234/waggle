//// A small line server for serve_test, which starts it in a VM of its own
//// (`erl -eval 'serve_child:main()'`) and drives it over stdin and stdout.

import gleam/erlang/process
import gleam/int
import gleam/string
import waggle/serve

pub fn main() -> Nil {
  serve.new(0, handle)
  |> serve.ready("ready")
  |> serve.on_ready(fn(count) {
    serve.write_line("after ready")
    count
  })
  |> serve.on_stop(fn(count, ending) {
    let why = case ending {
      serve.Stopped -> "stopped"
      serve.EndOfInput -> "end_of_input"
    }
    serve.write_line("stopping " <> int.to_string(count) <> " " <> why)
    case ending {
      serve.Stopped -> 3
      // A flush: many lines written just before the VM halts.
      serve.EndOfInput -> {
        int.range(from: 1, to: 2001, with: Nil, run: fn(_, n) {
          serve.write_line("flush " <> int.to_string(n))
        })
        0
      }
    }
  })
  |> serve.run
}

fn handle(count: Int, line: String) -> #(Int, serve.Next) {
  case line {
    "quit" -> #(count, serve.Stop)
    "boom" -> panic as "boom-in-handler"
    "crash-elsewhere" -> {
      // A crash report from another process must reach stderr, not stdout.
      let pid = process.spawn_unlinked(fn() { panic as "boom-elsewhere" })
      let monitor = process.monitor(pid)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(5000)
      process.sleep(50)
      sync_logger()
      #(count + 1, serve.Continue)
    }
    "echo " <> text -> {
      serve.write_line(text)
      #(count + 1, serve.Continue)
    }
    _ -> {
      serve.write_line("unknown " <> string.inspect(line))
      #(count + 1, serve.Continue)
    }
  }
}

@external(erlang, "serve_child_ffi", "sync_logger")
fn sync_logger() -> Nil
