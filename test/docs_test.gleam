//// The code samples in README.md and docs/*.md compile.
////
//// Each guide's samples live in a module under test/docs/ (README.md in
//// `docs/readme`, docs/getting-started.md in `docs/getting_started`, and
//// more in `docs/getting_started_*` if they don't fit in one), which
//// `gleam test` compiles. This test checks that every ```gleam block of a
//// guide appears in its module, give or take whitespace and commas (which
//// `gleam format` may move), so a sample can't drift from code that
//// compiles. A block right after a `<!-- not compiled -->` line is left out:
//// code for an older waggle, or a fragment that shows a mistake.

import gleam/list
import gleam/string

@external(erlang, "docs_test_ffi", "read_file")
fn read_file(path: String) -> Result(String, Nil)

@external(erlang, "docs_test_ffi", "sample_modules")
fn sample_modules(name: String) -> List(String)

@external(erlang, "docs_test_ffi", "guides")
fn guides() -> List(String)

pub fn every_doc_sample_compiles_test() {
  let missing = list.flat_map(guides(), missing_samples)
  assert missing == []
}

/// The samples of `guide` that its module doesn't hold, as "guide: first
/// line of the sample".
fn missing_samples(guide: String) -> List(String) {
  let assert Ok(text) = read_file(guide)
  let module = "test/docs/" <> module_name(guide) <> ".gleam"
  let code =
    sample_modules(module_name(guide))
    |> list.map(fn(path) {
      let assert Ok(code) = read_file(path)
      squeeze(code)
    })
    |> string.join("\n")
  samples(string.split(text, "\n"), False, [])
  |> list.flat_map(pieces)
  |> list.filter(fn(sample) { !string.contains(code, squeeze(sample)) })
  |> list.map(fn(sample) {
    let first = case string.split(string.trim(sample), "\n") {
      [first, ..] -> first
      [] -> ""
    }
    guide <> " (" <> module <> "): " <> first
  })
}

/// The parts of a sample that must each appear in the module as they are:
/// each import line on its own (a module sorts and groups its imports), and
/// each run of lines between blank lines (a sample may show imports and then
/// code that sits in a function body).
fn pieces(sample: String) -> List(String) {
  let #(imports, code) =
    string.split(sample, "\n")
    |> list.partition(fn(line) { string.starts_with(line, "import ") })
  list.append(imports, paragraphs(code, [], []))
}

fn paragraphs(
  lines: List(String),
  current: List(String),
  done: List(String),
) -> List(String) {
  case lines {
    [] -> list.reverse(close(current, done))
    [line, ..rest] ->
      case string.trim(line) {
        "" -> paragraphs(rest, [], close(current, done))
        _ -> paragraphs(rest, [line, ..current], done)
      }
  }
}

fn close(current: List(String), done: List(String)) -> List(String) {
  case current {
    [] -> done
    _ -> [string.join(list.reverse(current), "\n"), ..done]
  }
}

/// "docs/getting-started.md" -> "getting_started", "README.md" -> "readme".
fn module_name(guide: String) -> String {
  guide
  |> string.replace("docs/", "")
  |> string.replace(".md", "")
  |> string.replace("-", "_")
  |> string.lowercase
}

/// The ```gleam blocks, oldest first, without those marked not compiled.
fn samples(lines: List(String), skip: Bool, acc: List(String)) -> List(String) {
  case lines {
    [] -> list.reverse(acc)
    [line, ..rest] ->
      case string.trim(line) {
        "<!-- not compiled -->" -> samples(rest, True, acc)
        "```gleam" -> {
          let #(block, rest) =
            list.split_while(rest, fn(l) { string.trim(l) != "```" })
          case skip {
            True -> samples(rest, False, acc)
            False -> samples(rest, False, [string.join(block, "\n"), ..acc])
          }
        }
        "" -> samples(rest, skip, acc)
        _ -> samples(rest, False, acc)
      }
  }
}

/// The text without whitespace or commas.
fn squeeze(text: String) -> String {
  text
  |> string.to_graphemes
  |> list.filter(fn(g) {
    g != " " && g != "\n" && g != "\t" && g != "\r" && g != "\r\n" && g != ","
  })
  |> string.concat
}
