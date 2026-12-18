//// The samples of docs/rules-for-apply.md, compiled by `gleam test`;
//// docs_test checks each one is here.

import gleam/dynamic/decode
import gleam/json
import waggle
import waggle/disk
import waggle/hive

pub type Event {
  ModelSaid(model: String, same: Bool, p: Float)
  PersonDecided(same: Bool)
}

pub type Match {
  Match(answers: List(Bool), decided: Result(Bool, Nil), decided_at: Int)
}

pub fn apply(state: Match, logged: waggle.Logged(Event)) -> Match {
  case logged.event {
    PersonDecided(same:) ->
      Match(..state, decided: Ok(same), decided_at: logged.at)
    _ -> state
  }
}

pub fn model_calls_go_outside(run: waggle.Run(Match, Event), a, b) {
  waggle.background(run, fn() {
    let #(same, p) = ask_the_model(a, b)
    ModelSaid(model: "small", same:, p:)
  })
}

pub type Message {
  Message(id: String, event: Event)
}

pub fn repeats(matches, event: Event, message: Message) {
  hive.append_with(
    matches,
    "r_2",
    event,
    event_id: message.id,
    retries: 10,
    timeout: 2000,
  )
}

pub fn changing_the_event_type() {
  disk.logs_with("runs", disk.json(event_to_json, event_decoder()))
}

// ---------------------------------------------------------------- stand-ins

fn ask_the_model(_a: String, _b: String) -> #(Bool, Float) {
  #(True, 0.9)
}

fn event_to_json(event: Event) -> json.Json {
  case event {
    ModelSaid(model:, same:, p:) ->
      json.object([
        #("type", json.string("model_said")),
        #("model", json.string(model)),
        #("same", json.bool(same)),
        #("p", json.float(p)),
      ])
    PersonDecided(same:) ->
      json.object([
        #("type", json.string("person_decided")),
        #("same", json.bool(same)),
      ])
  }
}

fn event_decoder() -> decode.Decoder(Event) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "model_said" -> {
      use model <- decode.field("model", decode.string)
      use same <- decode.field("same", decode.bool)
      use p <- decode.field("p", decode.float)
      decode.success(ModelSaid(model:, same:, p:))
    }
    _ -> {
      use same <- decode.field("same", decode.bool)
      decode.success(PersonDecided(same:))
    }
  }
}
