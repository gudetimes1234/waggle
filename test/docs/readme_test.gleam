//// README.md's example, run twice in a fresh folder, each time in a VM of
//// its own: the second run reads the first one's events back from disk.

import waggle/command
import waggle/testing

pub fn readme_example_test() {
  let dir = testing.temp_dir("readme")
  assert run_in(dir) == "5 then 15\n"
  assert run_in(dir) == "20 then 30\n"
}

fn run_in(dir: String) -> String {
  let assert Ok(out) =
    command.new("/bin/sh", [
      "-c",
      "root=$PWD; cd \"$1\" && exec erl -noshell"
        <> " -pa \"$root\"/build/dev/erlang/*/ebin"
        <> " -eval 'docs@readme:main(), init:stop().'",
      "sh",
      dir,
    ])
    |> command.timeout(30_000)
    |> command.run
  assert out.exit_code == 0
  out.stdout
}
