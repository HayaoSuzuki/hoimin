import HoiminOracle.ReportPayloadShapeModel
import Lean.Data.Json

open HoiminOracle.ReportPayloadShape
open Lean (Json toJson)

private inductive Site | executed | reused | mutantOutput | baselineOutput | elapsed

private def Site.name : Site → String
  | .executed => "executed"
  | .reused => "reused"
  | .mutantOutput => "mutant_output"
  | .baselineOutput => "baseline_output"
  | .elapsed => "elapsed"

private def outputFields : List (String × Json) :=
  [("token", .str "output"), ("retained", toJson (1 : Nat)), ("observed", toJson (2 : Nat))]

private def elapsedFields : List (String × Json) :=
  [("secs", toJson (0 : Nat)), ("nanos", toJson (1 : Nat))]

private def exit (code : Nat) : Json := Json.mkObj [("Exit", toJson code)]

private def executionFields (output := Json.mkObj outputFields) (elapsed := Json.mkObj elapsedFields) :
    List (String × Json) :=
  [("termination", exit 1), ("output_state", .str "complete"), ("output", output), ("elapsed", elapsed)]

private def Site.fields : Site → List (String × Json)
  | .executed => executionFields
  | .reused => [("status", .str "killed")]
  | .mutantOutput | .baselineOutput => outputFields
  | .elapsed => elapsedFields

private def render (site : Site) (payload : Json) : Json :=
  match site with
  | .executed => Json.mkObj [("executed", payload)]
  | .reused => Json.mkObj [("reused", payload)]
  | .mutantOutput => Json.mkObj [("executed", Json.mkObj (executionFields (output := payload)))]
  | .elapsed => Json.mkObj [("executed", Json.mkObj (executionFields (elapsed := payload)))]
  | .baselineOutput => Json.mkObj [
    ("kind", .str "baseline_finished"), ("schema_version", toJson (10 : Nat)),
    ("sequence", toJson (2 : Nat)), ("run_id", .str "payload-shape"), ("termination", exit 0),
    ("elapsed_ms", toJson (1 : Nat)), ("resource_mode", .str "best_effort"), ("output", payload)]

private def cases (site : Site) : List (String × RecordEncoding String Json) :=
  let values := site.fields.map Prod.snd
  [("named", .named site.fields), ("positional", .positional values),
   ("short_positional", .positional (values.take (values.length - 1)))]

private def sites : List Site := [.executed, .reused, .mutantOutput, .baselineOutput, .elapsed]

private def wireJson : RecordEncoding String Json → Json
  | .named fields => Json.mkObj fields
  | .positional values => .arr values.toArray

private def fixture (site : Site) (name : String) (encoding : RecordEncoding String Json) : Json :=
  let input := (render site (wireJson encoding)).compress
  Json.mkObj [("id", .str s!"{site.name}_{name}"), ("site", .str site.name),
    ("raw", .str input), ("accepted", toJson (namedMembers encoding).isSome)]

private def corpus : String :=
  String.join (sites.flatMap fun site => (cases site).map fun (name, encoding) =>
    (fixture site name encoding).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus; return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale report-payload shape corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for site in sites do
      let names := site.fields.map Prod.fst
      let legacy := fun (encoding : RecordEncoding String Json) => match site with
        | .elapsed => namedMembers encoding
        | _ => legacyMembers names encoding
      for (name, encoding) in cases site do
        let accepted := (namedMembers encoding).isSome
        let oldAccepted := (legacy encoding).isSome
        let lostAlias := match site with
          | .elapsed => false
          | _ => name == "positional"
        unless oldAccepted == (accepted || lostAlias) do
          IO.eprintln s!"unexpected legacy outcome for {site.name}_{name}"
          return 2
        if lostAlias then IO.println s!"positional_alias: {site.name}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_report_payload_shape --output PATH | --check PATH | --sensitivity"
    return 2
