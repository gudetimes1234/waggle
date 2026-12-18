//// The samples of docs/projections.md, compiled and run by `gleam test`;
//// docs_test checks each one is here.

import gleam/dict
import gleam/int
import gleam/list
import gleam/string
import waggle/disk
import waggle/hive
import waggle/testing

pub fn projections_guide_test() {
  let dir = testing.temp_dir("projections-guide")
  // One log file per id under `dir`; each event adds to the total.
  let assert Ok(bees) =
    hive.new(disk.logs(dir), fn(_id) { 0 }, fn(total, n) { total + n })
    |> hive.start

  let assert Ok(totals) =
    hive.project(
      bees,
      ids: fn() { disk.ids(dir) },
      init: dict.new(),
      handle: fn(totals, id, _logged, state) { dict.insert(totals, id, state) },
    )

  let assert Ok(_) = hive.append(bees, "match-42", 5)
  let assert Ok(totals) = hive.caught_up(totals, 1000)
  assert dict.get(totals, "match-42") == Ok(5)

  let assert Ok(index) = side_effects(bees, dir)
  let assert Ok(_) = hive.append(bees, "match-7", 2)
  let assert Ok(rows) = hive.caught_up(index, 1000)
  assert list.sort(dict.values(rows), string.compare)
    == ["match-42: 5", "match-7: 2"]
  let assert Ok(index) = telling_the_start_apart(bees, dir)
  let assert Ok(rows) = hive.caught_up(index, 1000)
  assert list.sort(dict.values(rows), string.compare)
    == ["match-42: 5", "match-7: 2"]
  hive.stop(bees)
}

pub fn side_effects(bees, dir) {
  hive.project(
    bees,
    ids: fn() { disk.ids(dir) },
    init: dict.new(),
    handle: fn(rows, id, _logged, state) {
      let row = index_row(id, state)
      case dict.get(rows, id) == Ok(row) {
        // Nothing changed for this id: no write.
        True -> rows
        False -> {
          let rows = dict.insert(rows, id, row)
          write_index(dir <> "/index.txt", dict.values(rows))
          rows
        }
      }
    },
  )
}

pub fn telling_the_start_apart(bees, dir) {
  hive.project_with(
    bees,
    ids: fn() { disk.ids(dir) },
    init: dict.new(),
    // On start: build the rows, no writes.
    replay: fn(rows, id, _logged, state) {
      dict.insert(rows, id, index_row(id, state))
    },
    // Once, when every log is read: one write.
    replayed: fn(rows) {
      write_index(dir <> "/index.txt", dict.values(rows))
      rows
    },
    // Every event after that: a write when a row changes.
    handle: fn(rows, id, _logged, state) {
      let rows = dict.insert(rows, id, index_row(id, state))
      write_index(dir <> "/index.txt", dict.values(rows))
      rows
    },
  )
}

// ---------------------------------------------------------------- stand-ins

fn index_row(id: String, total: Int) -> String {
  id <> ": " <> int.to_string(total)
}

fn write_index(_path: String, _rows: List(String)) -> Nil {
  Nil
}
