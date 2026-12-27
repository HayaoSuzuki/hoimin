import HoiminOracle.ReportPayloadShapeModel
import Lean.Data.Json

namespace HoiminOracle.Cli.ReportPayloadShapeAuditMain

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

private def executionFields (output := Json.mkObj outputFields) (elapsed := Json.mkObj elapsedFields)
    (termination := exit 1) (outputState := Json.str "complete") :
    List (String × Json) :=
  [("termination", termination), ("output_state", outputState), ("output", output), ("elapsed", elapsed)]

private def baseline (output := Json.mkObj outputFields) (termination := exit 0)
    (mode := Json.str "best_effort") : Json :=
  Json.mkObj [("kind", .str "baseline_finished"), ("schema_version", toJson (10 : Nat)),
    ("sequence", toJson (2 : Nat)), ("run_id", .str "payload-shape"), ("termination", termination),
    ("elapsed_ms", toJson (1 : Nat)), ("resource_mode", mode), ("output", output)]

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
  | .baselineOutput => baseline (output := payload)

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

private structure EnumSite where
  site : String
  names : List String
  payloads : List (String × Json)
  render : Json → Json

private def enumSites : List EnumSite :=
  let terminationNames := ["Timeout", "OutOfMemory", "ProcessLimit", "Cancelled"]
  let exitPayload := [("Exit", toJson (0 : Nat))]
  let resourceNames := ["hard", "best_effort"]
  let executed := fun fields => Json.mkObj [("executed", Json.mkObj fields)]
  let reused := fun status => Json.mkObj [("reused", Json.mkObj [("status", status)])]
  [
    ⟨"outcome", ["not_run"], [("executed", Json.mkObj executionFields),
      ("reused", Json.mkObj [("status", .str "survived")])], id⟩,
    ⟨"termination", terminationNames, exitPayload,
      fun value => executed (executionFields (termination := value))⟩,
    ⟨"baseline_termination", terminationNames, exitPayload, fun value => baseline (termination := value)⟩,
    ⟨"output_state", ["complete", "close_timed_out"], [],
      fun value => executed (executionFields (outputState := value))⟩,
    ⟨"reuse_status", ["killed", "survived"], [], reused⟩,
    ⟨"resource_control_mode", resourceNames, [],
      fun value => Json.mkObj [("mode", value), ("mechanism", .str "portable")]⟩,
    ⟨"baseline_resource_mode", resourceNames, [], fun value => baseline (mode := value)⟩,
    ⟨"reported_status", ["killed"], [], id⟩,
    ⟨"mutant_resource_mode", resourceNames, [], id⟩
  ]

private def EnumSite.cases (site : EnumSite) : List (String × VariantEncoding String Json) :=
  (site.names.flatMap fun name => [(s!"{name}_name", .name name), (s!"{name}_null_object", .nullObject name)]) ++
    (site.payloads.flatMap fun (tag, value) =>
      [(s!"{tag}_payload", .tagged tag value), (s!"{tag}_bare", .name tag)]) ++
    [("unknown_name", .name "unknown")]

private def variantJson : VariantEncoding String Json → Json
  | .name tag => .str tag
  | .nullObject tag => Json.mkObj [(tag, .null)]
  | .tagged tag value => Json.mkObj [(tag, value)]

private def enumFixture (site : EnumSite) (name : String) (encoding : VariantEncoding String Json) : Json :=
  let input := (site.render (variantJson encoding)).compress
  Json.mkObj [("id", .str s!"{site.site}_{name}"), ("site", .str site.site), ("raw", .str input),
    ("accepted", toJson (variantAccepted site.names (site.payloads.map Prod.fst) encoding))]

private def corpus : String :=
  let records := sites.flatMap fun site => (cases site).map fun (name, encoding) => fixture site name encoding
  let enums := enumSites.flatMap fun site => site.cases.map fun (name, encoding) => enumFixture site name encoding
  String.join ((records ++ enums).map fun item => item.compress ++ "\n")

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
    for site in enumSites do
      let payloadTags := site.payloads.map Prod.fst
      for (name, encoding) in site.cases do
        let accepted := variantAccepted site.names payloadTags encoding
        let oldAccepted := legacyVariantAccepted site.names payloadTags encoding
        let lostAlias := match encoding with | .nullObject _ => true | _ => false
        unless oldAccepted == (accepted || lostAlias) do
          IO.eprintln s!"unexpected legacy outcome for {site.site}_{name}"
          return 2
        if lostAlias then IO.println s!"unit_object_alias: {site.site}_{name}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_report_payload_shape --output PATH | --check PATH | --sensitivity"
    return 2

end HoiminOracle.Cli.ReportPayloadShapeAuditMain

def main := HoiminOracle.Cli.ReportPayloadShapeAuditMain.main
