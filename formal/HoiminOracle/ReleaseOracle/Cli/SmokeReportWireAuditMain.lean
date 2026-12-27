import ReleaseOracle.SmokeReportWireModel
import HoiminOracle.ReportSequenceModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SmokeReportWireAuditMain

open ReleaseOracle.SmokeReportWire
open Lean (Json toJson)
open HoiminOracle.ReportSequence (Status Outcome statusOfOutcome reportedStatusMatches inconclusiveCount)
open HoiminOracle.ReportSequence (ArchiveEvent EventKind MutantId RunId archiveSequenceAccepted)

private def member (key value : String) : String × String :=
  ((Json.str key).compress, value)

private def objectJson (members : List (String × String)) : String :=
  "{" ++ String.intercalate "," (members.map fun (key, value) => key ++ ":" ++ value) ++ "}"

private def statusName : Status → String
  | .killed => "killed" | .survived => "survived" | .timeout => "timeout" | .outOfMemory => "out_of_memory"
  | .processLimit => "process_limit" | .error => "error" | .notRun => "not_run"

private def statuses : List Status :=
  [.killed, .survived, .timeout, .outOfMemory, .processLimit, .error, .notRun]

private def countFields (observed : List Status) (score : String) : List (String × String) :=
  (statuses.map fun status => member (statusName status) (toString (observed.count status))) ++
    [member "inconclusive" (toString (inconclusiveCount observed)), member "score" score]

private def finishWithCounts (counts : String) : String :=
  objectJson [member "kind" "\"run_finished\"", member "complete" "true", member "exit_code" "0",
    member "counts" counts]

private def finishForStatuses (observed : List Status) (score : String) : String :=
  finishWithCounts (objectJson (countFields observed score))

private def started := "{\"kind\":\"run_started\"}"
private def ordinaryOutput := "{\"token\":\"spool\",\"retained\":1,\"observed\":2}"
private def ordinaryElapsed := "{\"secs\":0,\"nanos\":1}"
private def ordinaryResourceMode := member "resource_mode" "\"best_effort\""
private def ordinaryResourceControl := member "resource_control" "{\"mode\":\"best_effort\",\"mechanism\":\"fixture\"}"
private def baseline := objectJson [
  member "kind" "\"baseline_finished\"", member "termination" "{\"Exit\":0}",
  member "elapsed_ms" "1", ordinaryResourceMode, member "output" ordinaryOutput]
private def mutant := "{\"kind\":\"mutant_finished\",\"status\":\"killed\",\"outcome\":{\"executed\":{\"termination\":{\"Exit\":1},\"output_state\":\"complete\",\"output\":" ++
  ordinaryOutput ++ ",\"elapsed\":" ++ ordinaryElapsed ++ "}}}"
private def finished := finishForStatuses [.killed] "1.0"
private def incomplete := finished.replace "\"complete\":true" "\"complete\":false"

private def envelope (sequence : Nat) (row : String) (extraFields : List (String × String) := [])
    (runId := "fixture-run") (schema := "10") (invalidSequenceToken : Option String := none) : String :=
  let fields := [member "run_id" (Json.str runId).compress,
    member "sequence" (invalidSequenceToken.getD (toString sequence)),
    member "schema_version" schema] ++ extraFields
  "{" ++ String.intercalate "," (fields.map fun (key, value) => key ++ ":" ++ value) ++
    "," ++ (row.drop 1).toString

private def mutationRows (index : Nat) (row : String) (mode : List (String × String)) : List String :=
  let candidate := s!"fixture-{index}"
  let id := (Json.str candidate).compress
  let sequence := toString (index + 1)
  let started := objectJson [member "kind" "\"mutant_started\"", member "mutant_id" id,
    member "mutant_sequence" sequence]
  let identity := objectJson [member "id" id, member "sequence" sequence, member "path" "\"ソース.py\""]
  [envelope (index * 2 + 3) started, envelope (index * 2 + 4) row (member "candidate" identity :: mode)]

private def runRows (mutants := [mutant]) (last := finished) (header := started) (baselineRow := baseline)
    (control := [ordinaryResourceControl]) (mutantMode := [ordinaryResourceMode]) : List String :=
  [envelope 1 header control, envelope 2 baselineRow] ++
    (mutants.zipIdx.flatMap fun (row, index) => mutationRows index row mutantMode) ++
    [envelope (mutants.length * 2 + 3) last]

private def runLines (newline : String) (last := finished) (terminated := true)
    (header := started) : String :=
  String.intercalate newline (runRows (last := last) (header := header)) ++
    if terminated then newline else ""

private inductive Encoding | complete | truncated | trailing | plain
  deriving DecidableEq

private structure Fixture where
  id : String
  stdout : String
  report : String
  encoding : Encoding := .complete
  completedRun : Bool := true
  summaryExit : ExitCode := .integer 0
  mutantExit : ExitCode := .integer 1
  duplicateCheckedField : Bool := false
  invalidVariant : Bool := false
  invalidEvidence : Bool := false
  invalidStatus : Bool := false
  invalidSummary : Bool := false
  invalidLifecycle : Bool := false
  invalidProcessEvidence : Bool := false
  readback : Option ReadbackPlan := none
  fileAdmission : Option ReportFilePlan := none

private def reportFixture (id stdout report : String) (encoding : Encoding := .complete)
    (completedRun := true) : Fixture :=
  { id, stdout, report, encoding, completedRun }

private def lf := runLines "\n"
private def crlf := runLines "\r\n"
private def cr := runLines "\r"

private def separators : List (String × Char) :=
  [("nel", Char.ofNat 0x85), ("line_separator", Char.ofNat 0x2028),
   ("paragraph_separator", Char.ofNat 0x2029)]

private def endings : List (String × String) := [("lf", "\n"), ("crlf", "\r\n"), ("cr", "\r")]

private def recordFixtures : List Fixture := separators.flatMap fun (name, separator) =>
  let text := String.singleton separator
  let rowsWithSeparator := runRows.map fun row => row.replace "ソース.py" ("ソース" ++ text ++ "名.py")
  let misplaced := runLines text
  { id := s!"{name}_between_json_objects", stdout := misplaced, report := misplaced } ::
    endings.map fun (ending, newline) =>
      let wire := String.intercalate newline rowsWithSeparator ++ newline
      { id := s!"{name}_inside_json_string_{ending}", stdout := wire, report := wire }

private def blankFixtures : List Fixture :=
  let otherBlanks : List (String × Char) := separators ++ [
    ("no_break_space", Char.ofNat 0xa0), ("file_separator", Char.ofNat 0x1c),
    ("vertical_tab", Char.ofNat 0xb), ("form_feed", Char.ofNat 0xc)]
  let blanks := ("ascii", " \t ") ::
    (otherBlanks.map fun (name, character) => (name, " " ++ String.singleton character ++ "\t"))
  blanks.flatMap fun (name, row) => endings.map fun (ending, newline) =>
    let rows := row :: runRows.flatMap (fun record => [" \t" ++ record, row])
    let wire := String.intercalate newline rows ++ newline
    reportFixture s!"blank_record_{name}_{ending}" wire wire

private def exitCodeJson : ExitCode → String
  | .integer value => toString value
  | .negativeZero => "-0"
  | .decimalZero => "0.0"
  | .exponentZero => "0e0"
  | .falseValue => "false"
  | .nullValue => "null"

private def exitFixtures : List Fixture :=
  let values : List (String × ExitCode) := [
    ("zero", .integer 0), ("one", .integer 1),
    ("i32_min", .integer (-(2 ^ 31))), ("i32_max", .integer (2 ^ 31 - 1)),
    ("below_i32", .integer (-(2 ^ 31) - 1)), ("above_i32", .integer (2 ^ 31)),
    ("negative_zero", .negativeZero), ("decimal_zero", .decimalZero),
    ("exponent_zero", .exponentZero), ("false", .falseValue), ("null", .nullValue)]
  values.flatMap fun (name, code) =>
    let literal := exitCodeJson code
    let summaryWire := runLines "\n" (finished.replace "\"exit_code\":0" ("\"exit_code\":" ++ literal))
    let survivorWire := runLines "\n" (finishForStatuses [.survived] "0.0")
    let mutantWire := if code == .integer 0 then
        (survivorWire.replace "\"Exit\":1" "\"Exit\":0").replace "\"status\":\"killed\"" "\"status\":\"survived\""
      else lf.replace "\"Exit\":1" ("\"Exit\":" ++ literal)
    [{ id := s!"summary_exit_{name}", stdout := summaryWire, report := summaryWire, summaryExit := code },
     { id := s!"mutant_exit_{name}", stdout := mutantWire, report := mutantWire, mutantExit := code }]

private def valueTokenJson (token : ValueToken) (replaceExtensions := false) : String :=
  match token with
  | .text value => (Json.str value).compress
  | .exponentNumber negative coefficient exponent =>
    (if negative then "-" else "") ++ s!"{coefficient}e{exponent}"
  | .nullValue => "null"
  | .nonstandard constant => if replaceExtensions then "0" else constant.spelling

private def configFixtures : List (String × List ValueToken) := [
  ("bare_nan", [.nonstandard .nan]),
  ("bare_infinity", [.nonstandard .infinity]),
  ("bare_negative_infinity", [.nonstandard .negativeInfinity]),
  ("mixed_with_bare_constant", [.text "NaN", .nonstandard .nan, .nullValue]),
  ("quoted_constants", [.text "NaN", .text "Infinity", .text "-Infinity"]),
  ("large_exponents", [.exponentNumber false 1 400, .exponentNumber true 1 400]),
  ("null_value", [.nullValue])]

private def configFixture (name : String) (tokens : List ValueToken) (replaceExtensions := false) :
    Fixture :=
  let values := String.intercalate "," (tokens.map fun token => valueTokenJson token replaceExtensions)
  let runStart := "{\"kind\":\"run_started\",\"normalized_config\":{\"opaque\":{\"values\":[" ++ values ++ "]}}}"
  let wire := runLines "\n" (header := runStart)
  reportFixture s!"config_value_{name}" wire wire

private structure FieldFixture where
  id : String
  object : ReportObject
  members : List (String × String)
  wire : String → String

private def runWithMutant (row : String) (earlierMutant := false) (survived := false) : String :=
  let counts := (if earlierMutant then [Status.killed] else []) ++
    [if survived then .survived else .killed]
  let score := if survived then (if earlierMutant then "0.5" else "0.0") else "1.0"
  let mutants := (if earlierMutant then [mutant] else []) ++ [row]
  String.intercalate "\n" (runRows mutants (finishForStatuses counts score)) ++ "\n"

private def mutantWithOutcome (outcome : String) (status := Status.killed) : String :=
  objectJson [member "kind" "\"mutant_finished\"", member "outcome" outcome,
    member "status" (Json.str (statusName status)).compress]

private def executed (fields : String) : String :=
  objectJson [member "executed" fields]

private def ordinaryEvidenceFields :=
  [member "output" ordinaryOutput, member "elapsed" ordinaryElapsed]

private def fieldFixtures : List FieldFixture :=
  let startKind := member "kind" "\"run_started\""
  let summaryKind := member "kind" "\"run_finished\""
  let mutantKind := member "kind" "\"mutant_finished\""
  let complete := member "complete" "true"
  let exitZero := member "exit_code" "0"
  let outputComplete := member "output_state" "\"complete\""
  let termination := member "termination" "{\"Exit\":1}"
  let conclusiveExecution := objectJson ([termination, outputComplete] ++ ordinaryEvidenceFields)
  let reused := objectJson [member "reused" "{\"status\":\"survived\"}"]
  let withStart := fun row => runLines "\n" (header := row)
  let withExecution := fun fields => runWithMutant (mutantWithOutcome (executed fields))
  [
    ⟨"initial_kind", .initialEvent, [startKind, startKind], withStart⟩,
    ⟨"summary_complete", .summary, [summaryKind, member "complete" "false", complete, exitZero],
      (runLines "\n" ·)⟩,
    ⟨"summary_complete_escaped", .summary,
      [summaryKind, complete, (r#""\u0063omplete""#, "true"), exitZero], (runLines "\n" ·)⟩,
    ⟨"summary_exit_code", .summary, [summaryKind, complete, member "exit_code" "3", exitZero],
      (runLines "\n" ·)⟩,
    ⟨"mutant_outcome_after_conclusive_mutant", .mutant,
      [mutantKind, member "outcome" "\"not_run\"", member "outcome" reused],
      fun row => runWithMutant row true⟩,
    ⟨"executed_variant", .outcome, [member "executed" "null", member "executed" conclusiveExecution],
      fun outcome => runWithMutant (mutantWithOutcome outcome)⟩,
    ⟨"execution_termination", .execution,
      [member "termination" "\"Timeout\"", termination, outputComplete] ++ ordinaryEvidenceFields,
      withExecution⟩,
    ⟨"execution_output_state", .execution,
      [termination, member "output_state" "\"close_timed_out\"", outputComplete] ++ ordinaryEvidenceFields,
      withExecution⟩,
    ⟨"termination_exit", .termination, [member "Exit" "1", member "Exit" "1"],
      fun result => withExecution (objectJson ([member "termination" result, outputComplete] ++ ordinaryEvidenceFields))⟩,
    ⟨"reused_variant", .outcome,
      [member "reused" "null", member "reused" "{\"status\":\"killed\"}"],
      fun outcome => runWithMutant (mutantWithOutcome outcome)⟩,
    ⟨"reuse_status", .reuse, [member "status" "\"inconclusive\"", member "status" "\"killed\""],
      fun evidence => runWithMutant (mutantWithOutcome (objectJson [member "reused" evidence]))⟩,
    ⟨"opaque_config", .opaque, [member "kind" "1", member "kind" "2", member "status" "0", member "status" "1"],
      fun fields => withStart (objectJson [startKind, member "normalized_config" fields])⟩,
    ⟨"separate_mutants", .mutant,
      [mutantKind, member "outcome" (executed conclusiveExecution), member "status" "\"killed\""],
      fun row => runWithMutant row true⟩,
    ⟨"duplicate_reported_status", .mutant, [mutantKind, member "outcome" (executed conclusiveExecution),
      member "status" "\"survived\"", member "status" "\"killed\""], (runWithMutant ·)⟩
  ]

private def FieldFixture.decodedMembers (input : FieldFixture) : Except String (List (String × String)) :=
  input.members.mapM fun (spelling, value) => do
    let decoded ← Json.parse spelling
    return (← decoded.getStr?, value)

private def fieldFixture (input : FieldFixture) : Except String Fixture := do
  let names := (← input.decodedMembers).map Prod.fst
  let wire := input.wire (objectJson input.members)
  return {
    id := s!"field_names_{input.id}"
    stdout := wire
    report := wire
    duplicateCheckedField := !uniqueCheckedKeys input.object.checkedFields names }

private def variantFixtures : List FieldFixture :=
  let exit := member "Exit" "1"
  let execution := fun termination => objectJson
    ([member "termination" termination, member "output_state" "\"complete\""] ++ ordinaryEvidenceFields)
  let asExecuted := member "executed" (execution (objectJson [exit]))
  let asReused := member "reused" "{\"status\":\"survived\"}"
  let unknown := member "unknown" "null"
  let withOutcome := fun row => runWithMutant (mutantWithOutcome row)
  let withEarlierOutcome := fun row => runWithMutant (mutantWithOutcome row) true
  let withTermination := fun result => withOutcome (executed (execution result))
  [
    ⟨"executed", .outcome, [asExecuted], withOutcome⟩,
    ⟨"reused", .outcome, [asReused],
      fun outcome => runWithMutant (mutantWithOutcome outcome .survived) (survived := true)⟩,
    ⟨"exit", .termination, [exit], withTermination⟩,
    ⟨"executed_then_reused", .outcome, [asExecuted, asReused], withOutcome⟩,
    ⟨"reused_then_executed", .outcome, [asReused, asExecuted], withOutcome⟩,
    ⟨"executed_with_unknown_tag", .outcome, [asExecuted, unknown], withOutcome⟩,
    ⟨"reused_with_unknown_tag", .outcome, [unknown, asReused], withOutcome⟩,
    ⟨"exit_with_timeout", .termination, [exit, member "Timeout" "null"], withTermination⟩,
    ⟨"unknown_tag_with_exit", .termination, [unknown, exit], withTermination⟩,
    ⟨"empty_outcome_after_conclusive_mutant", .outcome, [], withEarlierOutcome⟩,
    ⟨"unknown_tag_after_conclusive_mutant", .outcome, [unknown], withEarlierOutcome⟩,
    ⟨"empty_termination_after_conclusive_mutant", .termination, [],
      fun result => withEarlierOutcome (executed (execution result))⟩
  ]

private def variantFixture (input : FieldFixture) : Except String Fixture := do
  let members ← input.decodedMembers
  let wire := input.wire (objectJson input.members)
  let valid := (selectedVariant members).any fun (name, _) =>
    input.object.checkedFields.contains name
  return { id := s!"tagged_variant_{input.id}", stdout := wire, report := wire, invalidVariant := !valid }

private def evidenceValueJson : EvidenceValue → String
  | .text value => (Json.str value).compress
  | .number (.integer value) => toString value
  | .number .negativeZero => "-0"
  | .number (.nonInteger spelling) => spelling

private def evidenceField (name : String) : EvidenceObject → List (String × String)
  | .missing => []
  | .nonObject spelling => [member name spelling]
  | .object fields => [member name (objectJson (fields.map fun (key, value) =>
      member key (evidenceValueJson value)))]

private def spool (token retained observed : EvidenceValue) : EvidenceObject :=
  .object [("token", token), ("retained", retained), ("observed", observed)]

private def duration (secs nanos : EvidenceValue) : EvidenceObject :=
  .object [("secs", secs), ("nanos", nanos)]

private def integer (n : Int) : EvidenceValue := .number (.integer n)
private def standardSpool := spool (.text "spool") (integer 1) (integer 2)
private def standardDuration := duration (integer 0) (integer 1)

private def outputCases : List (String × EvidenceObject) := [
  ("missing_output", .missing), ("null_output", .nonObject "null"),
  ("positional_output", .nonObject "[\"spool\",1,2]"),
  ("missing_token", .object [("retained", integer 1), ("observed", integer 2)]),
  ("missing_observed", .object [("token", .text "spool"), ("retained", integer 1)]),
  ("extra_output_field", .object
    [("token", .text "spool"), ("retained", integer 1), ("observed", integer 2), ("other", integer 0)]),
  ("duplicate_output_field", .object
    [("token", .text "spool"), ("retained", integer 1), ("retained", integer 1), ("observed", integer 2)]),
  ("numeric_token", spool (integer 1) (integer 1) (integer 2)),
  ("negative_retained", spool (.text "spool") (integer (-1)) (integer 2)),
  ("negative_zero_retained", spool (.text "spool") (.number .negativeZero) (integer 2)),
  ("boolean_observed", spool (.text "spool") (integer 1) (.number (.nonInteger "true"))),
  ("float_observed", spool (.text "spool") (integer 1) (.number (.nonInteger "2.0"))),
  ("oversized_retained", spool (.text "spool") (integer (2 ^ 64)) (integer 2)),
  ("oversized_observed", spool (.text "spool") (integer 1) (integer (2 ^ 64))),
  ("max_spool_counts", spool (.text "spool") (integer (2 ^ 64 - 1)) (integer (2 ^ 64 - 1))),
  ("empty_spool", spool (.text "") (integer 0) (integer 0)),
]

private def durationCases : List (String × EvidenceObject) := [
  ("missing_elapsed", .missing), ("positional_elapsed", .nonObject "[0,1]"),
  ("missing_nanos", .object [("secs", integer 0)]),
  ("missing_secs", .object [("nanos", integer 0)]),
  ("extra_elapsed_field", .object [("secs", integer 0), ("nanos", integer 1), ("other", integer 2)]),
  ("duplicate_secs", .object [("secs", integer 0), ("secs", integer 0), ("nanos", integer 0)]),
  ("duplicate_nanos", .object [("secs", integer 0), ("nanos", integer 0), ("nanos", integer 0)]),
  ("negative_secs", duration (integer (-1)) (integer 0)),
  ("negative_nanos", duration (integer 0) (integer (-1))),
  ("negative_zero_nanos", duration (integer 0) (.number .negativeZero)),
  ("boolean_secs", duration (.number (.nonInteger "false")) (integer 0)),
  ("exponent_nanos", duration (integer 0) (.number (.nonInteger "1e0"))),
  ("oversized_secs", duration (integer (2 ^ 64)) (integer 1)),
  ("oversized_nanos", duration (integer 0) (integer 1000000000)),
  ("max_duration", duration (integer (2 ^ 64 - 1)) (integer 999999999)),
  ("zero_duration", duration (integer 0) (integer 0)),
]

private def executionFixture (name : String) (output elapsed : EvidenceObject)
    (earlierMutant := false) (unexpectedFields : List (String × String) := []) : Fixture :=
  let fields := [member "termination" "{\"Exit\":1}", member "output_state" "\"complete\""] ++
    evidenceField "output" output ++ evidenceField "elapsed" elapsed ++ unexpectedFields
  let wire := runWithMutant (mutantWithOutcome (executed (objectJson fields))) earlierMutant
  let valid := validExecutionEvidence output elapsed && unexpectedFields.isEmpty
  { id := s!"evidence_{name}", stdout := wire, report := wire, invalidEvidence := !valid }

private def evidenceFixtures : List Fixture :=
  let extraReuse := runWithMutant (mutantWithOutcome "{\"reused\":{\"status\":\"survived\",\"other\":null}}")
  (outputCases.map fun (name, output) => executionFixture name output standardDuration) ++
  (durationCases.map fun (name, elapsed) => executionFixture name standardSpool elapsed) ++
  [executionFixture "missing_output_after_valid_mutant" .missing standardDuration true,
   executionFixture "extra_execution_field" standardSpool standardDuration
     (unexpectedFields := [member "other" "null"]),
   { id := "evidence_extra_reuse_field", stdout := extraReuse, report := extraReuse, invalidEvidence := true }]

private def standardBaseline : BaselineEvidence :=
  { termination := some (.tagged "Exit" (.integer 0)), elapsedMillis := some (integer 1),
    resourceMode := some (.text "best_effort"), output := standardSpool }

private def baselineTerminationJson : BaselineTermination → String
  | .name tag => (Json.str tag).compress
  | .nullObject tag => objectJson [member tag "null"]
  | .tagged tag code => objectJson [member tag (exitCodeJson code)]

private def optionalEvidenceField (name : String) (value : Option EvidenceValue) : List (String × String) :=
  value.toList.map fun item => member name (evidenceValueJson item)

private def processEvidenceFixture (name : String) (rows : List String) (accepted : Bool) : Fixture :=
  let wire := String.intercalate "\n" rows ++ "\n"
  { id := s!"process_evidence_{name}", stdout := wire, report := wire, invalidProcessEvidence := !accepted }

private def baselineFixture (name : String) (evidence : BaselineEvidence)
    (extraFields : List (String × String) := []) : Fixture :=
  let termination := evidence.termination.toList.map fun value => member "termination" (baselineTerminationJson value)
  let row := objectJson ([member "kind" "\"baseline_finished\""] ++ termination ++
    optionalEvidenceField "elapsed_ms" evidence.elapsedMillis ++
    optionalEvidenceField "resource_mode" evidence.resourceMode ++ evidenceField "output" evidence.output ++ extraFields)
  processEvidenceFixture s!"baseline_{name}" (runRows (baselineRow := row))
    (validBaselineEvidence evidence && extraFields.isEmpty)

private def baselineEvidenceFixtures : List Fixture :=
  let terminations : List (String × Option BaselineTermination) := [
    ("missing_termination", none), ("bare_exit", some (.name "Exit")), ("timeout_alias", some (.nullObject "Timeout")),
    ("timeout", some (.name "Timeout")), ("nonzero_exit", some (.tagged "Exit" (.integer 1))),
    ("negative_zero_exit", some (.tagged "Exit" .negativeZero)),
    ("false_exit", some (.tagged "Exit" .falseValue)), ("float_exit", some (.tagged "Exit" .decimalZero)),
    ("exit_above_i32", some (.tagged "Exit" (.integer (2 ^ 31))))]
  let elapsed : List (String × Option EvidenceValue) := [
    ("elapsed_missing", none), ("elapsed_boolean", some (.number (.nonInteger "true"))),
    ("elapsed_fractional", some (.number (.nonInteger "1.0"))), ("elapsed_negative_zero", some (.number .negativeZero)),
    ("elapsed_negative", some (integer (-1))), ("elapsed_above_u64", some (integer (2 ^ 64))),
    ("elapsed_max", some (integer (2 ^ 64 - 1))), ("elapsed_zero", some (integer 0))]
  let modes : List (String × Option EvidenceValue) := [
    ("mode_missing", none), ("mode_unknown", some (.text "soft")), ("mode_hard", some (.text "hard")),
    ("mode_object_alias", some (.number (.nonInteger "{\"best_effort\":null}")))]
  (outputCases.map fun (name, output) => baselineFixture name { standardBaseline with output }) ++
  (terminations.map fun (name, termination) => baselineFixture name { standardBaseline with termination }) ++
  (elapsed.map fun (name, elapsedMillis) => baselineFixture name { standardBaseline with elapsedMillis }) ++
  (modes.map fun (name, resourceMode) => baselineFixture name { standardBaseline with resourceMode }) ++
  [baselineFixture "unknown_field" standardBaseline [member "other" "null"],
    baselineFixture "duplicate_termination" standardBaseline [member "termination" "{\"Exit\":0}"]]

private def resourceEvidenceFixtures : List Fixture :=
  let mode := ("mode", EvidenceValue.text "hard")
  let mechanism := ("mechanism", EvidenceValue.text "fixture")
  let controls : List (String × EvidenceObject) := [
    ("hard", .object [mode, mechanism]),
    ("missing", .missing), ("positional", .nonObject "[\"hard\",\"fixture\"]"), ("null", .nonObject "null"),
    ("missing_mode", .object [mechanism]), ("extra_field", .object [mode, mechanism, ("other", integer 0)]),
    ("duplicate_mode", .object [mode, mechanism, mode]),
    ("object_mode", .object [("mode", .number (.nonInteger "{\"hard\":null}")), mechanism]),
    ("boolean_mechanism", .object [mode, ("mechanism", .number (.nonInteger "true"))])]
  let modes : List (String × Option EvidenceValue) := [
    ("hard", some (.text "hard")), ("missing", none), ("unknown", some (.text "Hard")),
    ("object_alias", some (.number (.nonInteger "{\"hard\":null}")))]
  (controls.map fun (name, control) =>
    processEvidenceFixture s!"header_resource_control_{name}" (runRows (control := evidenceField "resource_control" control))
      (validResourceControl control)) ++
  (modes.map fun (name, mode) =>
    processEvidenceFixture s!"mutant_resource_mode_{name}"
      (runRows (mutantMode := optionalEvidenceField "resource_mode" mode)) (mode.any validResourceMode))

private def processEvidenceFixtures : List Fixture := baselineEvidenceFixtures ++ resourceEvidenceFixtures

private def outcomeJson : Outcome → String
  | .notRun => "\"not_run\""
  | .reused status =>
    objectJson [member "reused" (objectJson [member "status"
      (match status with | .killed => "\"killed\"" | .survived => "\"survived\"")])]
  | .executed termination outputState =>
    let terminationJson := match termination with
      | .exitZero => "{\"Exit\":0}" | .exitNonzero => "{\"Exit\":1}"
      | .timeout => "\"Timeout\"" | .outOfMemory => "\"OutOfMemory\""
      | .processLimit => "\"ProcessLimit\"" | .cancelled => "\"Cancelled\""
    let stateJson := match outputState with
      | .complete => "\"complete\"" | .closeTimedOut => "\"close_timed_out\""
    executed (objectJson ([member "termination" terminationJson, member "output_state" stateJson] ++ ordinaryEvidenceFields))

private def statusFixture (name : String) (outcome : Outcome) (reported : Option Status)
    (nonString := false) : Fixture :=
  let status := statusOfOutcome outcome
  let claimed := if nonString then [member "status" "{\"killed\":null}"]
    else reported.toList.map fun value => member "status" (Json.str (statusName value)).compress
  let row := objectJson ([member "kind" "\"mutant_finished\"", member "outcome" (outcomeJson outcome)] ++ claimed)
  let observed := if status.conclusive then [status] else [.killed, status]
  let score := if status == .survived then "0.0" else "1.0"
  let mutants := (if status.conclusive then [] else [mutant]) ++ [row]
  let rows := runRows mutants (finishForStatuses observed score)
  let wire := String.intercalate "\n" rows ++ "\n"
  { id := s!"reported_status_{name}", stdout := wire, report := wire,
    invalidStatus := nonString || !reportedStatusMatches outcome reported,
    invalidSummary := !status.conclusive }

private def statusFixtures : List Fixture :=
  let exit := Outcome.executed .exitNonzero .complete
  let nonconclusive := [
    ("close_timeout", Outcome.executed .exitZero .closeTimedOut),
    ("timeout", .executed .timeout .complete),
    ("out_of_memory", .executed .outOfMemory .complete),
    ("process_limit", .executed .processLimit .complete),
    ("cancelled", .executed .cancelled .complete),
    ("not_run", .notRun)]
  [statusFixture "wrong_execution" exit (some .survived),
   statusFixture "wrong_reuse" (.reused .survived) (some .killed),
   statusFixture "missing" exit none,
   statusFixture "object" exit none (nonString := true)] ++
  (nonconclusive.flatMap fun (name, outcome) => [
    statusFixture s!"{name}_claimed_killed" outcome (some .killed),
    statusFixture s!"{name}_invalid_completion" outcome (some (statusOfOutcome outcome))])

private def summaryFixtures : List Fixture :=
  let counts := countFields [.killed] "1.0"
  let killed := member "killed" "1"
  let wrongCount := counts.map fun field =>
    if field == killed then member "killed" "2" else field
  let replaceScore := fun score => counts.map fun field =>
    if field.1 == (member "score" "").1 then member "score" score else field
  let badSummary := fun (name, last) =>
    let wire := runLines "\n" last
    { id := s!"summary_evidence_{name}", stdout := wire, report := wire, invalidSummary := true : Fixture }
  let survived := mutantWithOutcome (outcomeJson (.reused .survived)) .survived
  let fractionalRows := runRows [mutant, survived, survived]
    (finishForStatuses [.killed, .survived, .survived] "0.3333333333333333")
  let fractionalWire := String.intercalate "\n" fractionalRows ++ "\n"
  let zeroScore := String.intercalate "\n" (runRows [survived] (finishForStatuses [.survived] "-0")) ++ "\n"
  [
    reportFixture "summary_fractional_score" fractionalWire fractionalWire,
    reportFixture "summary_negative_zero_score" zeroScore zeroScore,
    badSummary ("missing_counts", "{\"kind\":\"run_finished\",\"complete\":true,\"exit_code\":0}"),
    badSummary ("missing_killed", finishWithCounts (objectJson (counts.filter (· != killed)))),
    badSummary ("wrong_killed", finishWithCounts (objectJson wrongCount)),
    badSummary ("wrong_inconclusive", finishWithCounts
      (objectJson (counts.map fun field =>
        if field.1 == (member "inconclusive" "").1 then member "inconclusive" "1" else field))),
    badSummary ("boolean_killed", finishWithCounts
      (objectJson (counts.map fun field => if field == killed then member "killed" "true" else field))),
    badSummary ("fractional_count", finishWithCounts
      (objectJson (counts.map fun field => if field == killed then member "killed" "1.0" else field))),
    badSummary ("duplicate_count", finishWithCounts (objectJson (counts ++ [killed]))),
    badSummary ("extra_count", finishWithCounts (objectJson (counts ++ [member "irrelevant" "0"]))),
    badSummary ("wrong_score", finishWithCounts (objectJson (replaceScore "0.5"))),
    badSummary ("boolean_score", finishWithCounts (objectJson (replaceScore "true"))),
    badSummary ("null_score", finishWithCounts (objectJson (replaceScore "null")))
  ]

private structure LifecycleRow where
  archived : ArchiveEvent
  schema : Nat := 10
  invalidSequenceToken : Option String := none
  unknownKind : Bool := false

private def lifecycleRow (sequence : Nat) (kind : EventKind) (runId := RunId.first) : LifecycleRow :=
  { archived := .report ⟨runId, sequence, kind⟩ }

private def lifecycleBaseline (sequence : Nat) : LifecycleRow :=
  { archived := .baseline .first sequence }

private def mutantName (id : MutantId) : String :=
  match id with | .alpha => "\"alpha\"" | .beta => "\"beta\""

private def lifecycleRowJson (row : LifecycleRow) (last : String) : String :=
  let event := row.archived.event
  let body := if row.unknownKind then "{\"kind\":\"unknown\"}" else match event.kind with
    | .runStarted => started
    | .diagnostic => if row.archived.isBaseline then baseline
        else "{\"kind\":\"diagnostic\",\"level\":\"info\",\"code\":\"fixture\",\"message\":\"fixture\"}"
    | .runFinished => last
    | .mutantStarted id sequence => objectJson [member "kind" "\"mutant_started\"",
        member "mutant_id" (mutantName id), member "mutant_sequence" (toString sequence)]
    | .mutantFinished id sequence outcome =>
      let candidate := objectJson [member "id" (mutantName id), member "sequence" (toString sequence)]
      objectJson [member "kind" "\"mutant_finished\"", member "candidate" candidate,
        member "outcome" (outcomeJson outcome), member "status" (Json.str (statusName (statusOfOutcome outcome))).compress]
  let runId := match event.runId with | .first => "fixture-run" | .second => "other-run"
  let extraFields := match event.kind with
    | .runStarted => [ordinaryResourceControl]
    | .mutantFinished .. => [ordinaryResourceMode]
    | _ => []
  envelope event.sequence body extraFields (runId := runId) (schema := toString row.schema)
    (invalidSequenceToken := row.invalidSequenceToken)

private def lifecycleCases : List (String × List LifecycleRow) :=
  let header := lifecycleRow 1 .runStarted
  let baselineRow := lifecycleBaseline 2
  let startAlpha := lifecycleRow 3 (.mutantStarted .alpha 1)
  let outcome := Outcome.executed .exitNonzero .complete
  let finishAlpha := lifecycleRow 4 (.mutantFinished .alpha 1 outcome)
  let finishRun := lifecycleRow 5 .runFinished
  let finishedMutation := [header, baselineRow, startAlpha, finishAlpha]
  [
    ("matching", finishedMutation ++ [finishRun]),
    ("sequence_gap", finishedMutation ++ [lifecycleRow 9 .runFinished]),
    ("sequence_at_u64_max", finishedMutation ++ [lifecycleRow (2 ^ 64 - 1) .runFinished]),
    ("interleaved_mutants", [header, baselineRow, startAlpha, lifecycleRow 4 (.mutantStarted .beta 2),
      lifecycleRow 5 (.mutantFinished .beta 2 outcome), lifecycleRow 6 .diagnostic,
      lifecycleRow 7 (.mutantFinished .alpha 1 outcome), lifecycleRow 8 .runFinished]),
    ("repeat_sequence", finishedMutation ++ [lifecycleRow 4 .runFinished]),
    ("decreasing_sequence", finishedMutation ++ [lifecycleRow 2 .runFinished]),
    ("sequence_above_u64_max", finishedMutation ++ [lifecycleRow (2 ^ 64) .runFinished]),
    ("fractional_sequence", finishedMutation ++ [{ finishRun with invalidSequenceToken := some "5.0" }]),
    ("boolean_sequence", finishedMutation ++ [{ finishRun with invalidSequenceToken := some "true" }]),
    ("negative_zero_sequence", finishedMutation ++ [{ finishRun with invalidSequenceToken := some "-0" }]),
    ("wrong_schema", finishedMutation ++ [{ finishRun with schema := 9 }]),
    ("foreign_run", finishedMutation ++ [lifecycleRow 5 .runFinished (runId := .second)]),
    ("unknown_event_kind", finishedMutation ++ [{ lifecycleRow 5 .diagnostic with unknownKind := true },
      lifecycleRow 6 .runFinished]),
    ("second_run_started", finishedMutation ++ [lifecycleRow 5 .runStarted, lifecycleRow 6 .runFinished]),
    ("events_after_finish", finishedMutation ++ [finishRun, lifecycleRow 6 .diagnostic, lifecycleRow 7 .runFinished]),
    ("baseline_missing", [header, startAlpha, finishAlpha, finishRun]),
    ("baseline_repeated", finishedMutation ++ [lifecycleBaseline 5, lifecycleRow 6 .runFinished]),
    ("baseline_late", [header, lifecycleRow 2 (.mutantStarted .alpha 1), lifecycleBaseline 3,
      finishAlpha, finishRun]),
    ("mutant_start_missing", [header, baselineRow, finishAlpha, finishRun]),
    ("mutant_start_id_mismatch", [header, baselineRow, lifecycleRow 3 (.mutantStarted .beta 1),
      finishAlpha, finishRun]),
    ("mutant_start_sequence_mismatch", [header, baselineRow, lifecycleRow 3 (.mutantStarted .alpha 2),
      finishAlpha, finishRun]),
    ("mutant_start_repeated", [header, baselineRow, startAlpha,
      lifecycleRow 4 (.mutantStarted .alpha 1), lifecycleRow 5 (.mutantFinished .alpha 1 outcome),
      lifecycleRow 6 .runFinished]),
    ("mutant_reused_identity", finishedMutation ++ [lifecycleRow 5 (.mutantStarted .alpha 1),
      lifecycleRow 6 (.mutantFinished .alpha 1 outcome), lifecycleRow 7 .runFinished]),
    ("mutant_finish_repeated", finishedMutation ++ [lifecycleRow 5 (.mutantFinished .alpha 1 outcome),
      lifecycleRow 6 .runFinished]),
    ("active_mutants_at_finish", finishedMutation ++ [lifecycleRow 5 (.mutantStarted .beta 2),
      lifecycleRow 6 .runFinished]),
  ]

private def lifecycleFixtures : List Fixture := lifecycleCases.map fun (name, rows) =>
  let outcomes := rows.filterMap fun row => match row.archived.event.kind with
    | .mutantFinished _ _ outcome => some outcome
    | _ => none
  let last := finishForStatuses (outcomes.map statusOfOutcome) "1.0"
  let wire := String.intercalate "\n" (rows.map fun row => lifecycleRowJson row last) ++ "\n"
  let validEnvelope := rows.all fun row =>
    row.schema == 10 && decide (row.archived.event.sequence < 2 ^ 64) &&
      row.invalidSequenceToken.isNone && !row.unknownKind
  let valid := validEnvelope && archiveSequenceAccepted (rows.map (·.archived))
  { id := s!"lifecycle_{name}", stdout := wire, report := wire, invalidLifecycle := !valid }

private def fixtures : List Fixture := [
  reportFixture "identical_lf_is_accepted" lf lf,
  reportFixture "identical_crlf_is_accepted" crlf crlf,
  reportFixture "crlf_stdout_does_not_match_lf_report" crlf lf,
  reportFixture "lf_stdout_does_not_match_crlf_report" lf crlf,
  reportFixture "identical_cr_is_accepted" cr cr,
  reportFixture "cr_stdout_does_not_match_lf_report" cr lf,
  (let wire := envelope 1 started [ordinaryResourceControl] ++ "\r\n" ++ String.intercalate "\r" runRows.tail ++ "\n"
   reportFixture "equal_mixed_newlines_are_accepted" wire wire),
  reportFixture "missing_final_newline_is_a_byte_mismatch" lf (runLines "\n" finished false),
  reportFixture "truncated_frame_is_rejected" crlf crlf .truncated,
  reportFixture "trailing_frame_is_rejected" lf lf .trailing,
  reportFixture "plain_report_is_rejected" lf lf .plain,
  reportFixture "matching_bytes_still_require_completed_run" (runLines "\r\n" incomplete)
      (runLines "\r\n" incomplete) .complete false
] ++ recordFixtures ++ blankFixtures ++ exitFixtures ++
  (configFixtures.map fun (name, values) => configFixture name values)

private def frame (fixture : Fixture) : Frame :=
  match fixture.encoding with
  | .complete => .complete fixture.report.toUTF8.data.toList
  | .truncated => .truncated
  | .trailing => .trailing
  | .plain => .invalid

private def encodingName : Encoding → String
  | .complete => "complete" | .truncated => "truncated" | .trailing => "trailing" | .plain => "plain"

-- Python 3.14 str.strip treats these codepoints as whitespace.
private def legacyBlankRecord (row : List Char) : Bool :=
  row.all fun c =>
    ([9, 10, 11, 12, 13, 28, 29, 30, 31, 32, 0x85, 0xa0, 0x1680, 0x2028,
      0x2029, 0x202f, 0x205f, 0x3000] ++ (List.range 11).map (0x2000 + ·)).contains c.toNat

-- Json.parse also enforces unique keys. For the syntax check alone,
-- prefix every string with its ordinal. This preserves delimiters and
-- escapes while making even equivalent key spellings distinct. Field
-- validation and byte comparisons still use the original wire.
private def recordSyntax (row : List Char) : Bool := Id.run do
  if (Json.parse (String.ofList row)).isOk then return true
  let mut text := ""
  let mut quoted := false
  let mut escaped := false
  let mut ordinal := 0
  for c in row do
    text := text.push c
    if escaped then
      escaped := false
    else if quoted && c == '\\' then
      escaped := true
    else if c == '"' then
      quoted := !quoted
      if quoted then
        text := text ++ toString ordinal ++ ":"
        ordinal := ordinal + 1
  return (Json.parse text).isOk

private def parsesRecords (stdout : String) (unicodeLines := false) (unicodeBlank := false) : Bool :=
  let blank := if unicodeBlank then legacyBlankRecord else blankRecord
  (records stdout.toList unicodeLines).all fun row =>
    blank row || recordSyntax row

private def legacySummaryExit (code : ExitCode) : Bool :=
  successfulExitCode code ||
    [ExitCode.negativeZero, .decimalZero, .exponentZero, .falseValue].contains code

private def legacyMutantExit : ExitCode → Bool
  | .integer _ | .negativeZero => true
  | _ => false

private def readbackFixtures : List Fixture :=
  let one (name : String) (captured : NativeReadback) (replacement : Option NativeReadback := none) : Fixture :=
    { id := s!"native_readback_{name}", stdout := lf, report := lf, readback := some ⟨captured, replacement⟩ }
  [
    one "both_usable" usableSnapshot,
    one "native_rejects" .commandFailed,
    one "malformed_json" .invalidJson,
    one "invalid_inputs" .invalidInputs,
    one "empty_inputs" (.inputs []),
    one "only_one_input" (.inputs [.snapshot]),
    one "extra_input" (.inputs [.snapshot, .snapshot, .snapshot]),
    one "first_unusable" (.inputs [.unusable, .snapshot]),
    one "second_unusable" (.inputs [.snapshot, .unusable]),
    one "wrong_source" (.inputs [.snapshot, .wrongSource]),
    one "contradictory_reason" (.inputs [.snapshot, .contradictory]),
    one "truthy_usable" (.inputs [.snapshot, .truthy]),
    one "missing_reason" (.inputs [.snapshot, .missingReason]),
    one "repeated_source" (.inputs [.snapshot, .repeatedSource]),
    one "replacement_cannot_repair_rejected_report" .commandFailed (some usableSnapshot),
    one "replacement_cannot_damage_usable_report" usableSnapshot (some .commandFailed),
  ]

private def fileAdmissionFixtures : List Fixture :=
  let one (name : String) (opened : ReportFileEntry) (replacement : Option ReportFileEntry := none) : Fixture :=
    { id := s!"report_file_{name}", stdout := lf, report := lf, fileAdmission := some ⟨opened, replacement⟩ }
  [
    one "regular" .regular,
    one "symlink_to_regular" .symlinkToRegular,
    one "fifo_without_writer" .fifo,
    one "symlink_to_fifo_without_writer" .symlinkToFifo,
    one "directory" .directory,
    one "missing" .missing,
    one "regular_with_wrong_bytes" .differentBytes,
    one "regular_replaced_by_fifo" .regular (some .fifo),
    one "regular_replaced_by_different_file" .regular (some .differentBytes),
    one "fifo_replaced_by_regular" .fifo (some .regular),
    one "wrong_bytes_replaced_by_regular" .differentBytes (some .regular),
  ]

private def observe (fixture : Fixture) (textPipe := false) (unicodeLines := false)
    (uncheckedExits := false) (unicodeBlank := false) (allowDuplicates := false)
    (allowInvalidVariant := false) (ignoreEvidence := false) (ignoreResult := false)
    (ignoreLifecycle := false) (ignoreProcessEvidence := false)
    (skipReadback := false) (reopenProducer := false) : Bool :=
  let summaryExit := if uncheckedExits then legacySummaryExit else successfulExitCode
  let mutantExit := if uncheckedExits then legacyMutantExit else conclusiveExitCode
  let completed := fixture.completedRun && summaryExit fixture.summaryExit && mutantExit fixture.mutantExit
  accepts fixture.stdout.toUTF8.data.toList (frame fixture) completed textPipe &&
    parsesRecords fixture.stdout unicodeLines unicodeBlank &&
    (allowDuplicates || !fixture.duplicateCheckedField) &&
    (allowInvalidVariant || !fixture.invalidVariant) &&
    (ignoreEvidence || !fixture.invalidEvidence) &&
    (ignoreResult || (!fixture.invalidStatus && !fixture.invalidSummary)) &&
    (ignoreLifecycle || !fixture.invalidLifecycle) &&
    (ignoreProcessEvidence || !fixture.invalidProcessEvidence) &&
    (skipReadback || validReadback (observeReadback (fixture.readback.getD {}) reopenProducer)) &&
    observeReportFile (fixture.fileAdmission.getD {}) == .matchingBytes

private def fileEntryJson : ReportFileEntry → Json
  | .regular => .str "regular"
  | .differentBytes => .str "different_bytes"
  | .symlinkToRegular => .str "symlink_to_regular"
  | .fifo => .str "fifo"
  | .symlinkToFifo => .str "symlink_to_fifo"
  | .directory => .str "directory"
  | .missing => .str "missing"

private def fileObservationJson : ReportFileObservation → Json
  | .matchingBytes => .str "matching_bytes"
  | .differentBytes => .str "different_bytes"
  | .nonRegular => .str "non_regular"
  | .missing => .str "missing"
  | .waitingForWriter => .str "waiting_for_writer"

private def fileAdmissionJson (plan : ReportFilePlan) : Json :=
  Json.mkObj ([("opened", fileEntryJson plan.opened), ("outcome", fileObservationJson (observeReportFile plan))] ++
    (plan.replacement.toList.map fun entry => ("replacement", fileEntryJson entry)))

private def readbackInputJson : ReadbackInput → Json
  | .snapshot => .str "snapshot"
  | .unusable => .str "unusable"
  | .wrongSource => .str "wrong_source"
  | .contradictory => .str "contradictory"
  | .truthy => .str "truthy"
  | .repeatedSource => .str "repeated_source"
  | .missingReason => .str "missing_reason"

private def nativeReadbackJson : NativeReadback → Json
  | .commandFailed => Json.mkObj [("outcome", .str "command_failed")]
  | .invalidJson => Json.mkObj [("outcome", .str "invalid_json")]
  | .invalidInputs => Json.mkObj [("outcome", .str "invalid_inputs")]
  | .inputs rows => Json.mkObj [("outcome", .str "inputs"), ("rows", .arr (rows.map readbackInputJson).toArray)]

private def readbackPlanJson (plan : ReadbackPlan) : Json :=
  Json.mkObj ([("captured", nativeReadbackJson plan.captured)] ++
    (plan.replacement.toList.map fun result => ("replacement", nativeReadbackJson result)))

private def fixtureJson (fixture : Fixture) : Json :=
  Json.mkObj ([
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("stdout", .str fixture.stdout), ("report", .str fixture.report),
    ("encoding", .str (encodingName fixture.encoding)),
    ("exit_failure", if !successfulExitCode fixture.summaryExit then .str "summary"
      else if !conclusiveExitCode fixture.mutantExit then .str "mutant" else .null),
    ("jsonl_valid", toJson (parsesRecords fixture.stdout)), ("expected", toJson (observe fixture)),
  ] ++ (if fixture.duplicateCheckedField then [("duplicate_checked_field", toJson true)] else []) ++
    (if fixture.invalidVariant then [("invalid_variant", toJson true)] else []) ++
    (if fixture.invalidEvidence then [("invalid_evidence", toJson true)] else []) ++
    (if fixture.invalidStatus then [("invalid_status", toJson true)] else []) ++
    (if fixture.invalidSummary then [("invalid_summary", toJson true)] else []) ++
    (if fixture.invalidLifecycle then [("invalid_lifecycle", toJson true)] else []) ++
    (if fixture.invalidProcessEvidence then [("invalid_process_evidence", toJson true)] else []) ++
    (fixture.readback.toList.map fun plan => ("native_readback", readbackPlanJson plan)) ++
    (fixture.fileAdmission.toList.map fun plan => ("file_admission", fileAdmissionJson plan)))

private structure CaptureFixture where
  id : String
  limit : Nat
  chunks : List OutputChunk

private def captureFixtures : List CaptureFixture := [
  ⟨"empty_capture_zero_limit", 0, []⟩,
  ⟨"first_byte_exceeds_zero_limit", 0, [(.stdout, 1)]⟩,
  ⟨"exact_limit_both_streams", 131072, [(.stdout, 131072), (.stderr, 131072)]⟩,
  ⟨"per_stream_budget", 8, [(.stdout, 7), (.stderr, 7)]⟩,
  ⟨"stdout_over_limit_one_chunk", 8, [(.stdout, 9)]⟩,
  ⟨"stderr_over_limit_one_chunk", 8, [(.stderr, 9)]⟩,
  ⟨"stdout_over_limit_across_chunks", 8, [(.stdout, 6), (.stderr, 7), (.stdout, 3)]⟩,
  ⟨"stderr_over_limit_across_chunks", 8, [(.stderr, 4), (.stdout, 8), (.stderr, 5)]⟩,
  ⟨"both_below_limit", 8, [(.stdout, 3), (.stderr, 2), (.stdout, 4), (.stderr, 5)]⟩,
  ⟨"stdout_overflow_precedes_later_output", 8, [(.stdout, 9), (.stderr, 6), (.stdout, 4)]⟩,
]

private def outputChannelName : OutputChannel → String
  | .stdout => "stdout"
  | .stderr => "stderr"

private def captureFixtureJson (fixture : CaptureFixture) : Json :=
  let result := outputCapture fixture.limit fixture.chunks
  let chunks := fixture.chunks.map fun (channel, count) => Json.mkObj [
    ("channel", .str (outputChannelName channel)), ("bytes", toJson count)]
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str s!"capture_{fixture.id}"),
    ("capture_budget", Json.mkObj [
      ("limit", toJson fixture.limit), ("chunks", .arr chunks.toArray),
      ("overflow", toJson (result.overflow.map outputChannelName)),
      ("stdout_bytes", toJson result.stdoutBytes), ("stderr_bytes", toJson result.stderrBytes)])]

private inductive DiagnosticFormat | text | quoted | bytes
  deriving DecidableEq

private structure DiagnosticFixture where
  id : String
  format : DiagnosticFormat
  limit : Nat
  source : String

private def diagnosticFixtures : List DiagnosticFixture := [
  ⟨"empty_zero_limit", .text, 0, ""⟩,
  ⟨"whole_value_omitted_at_zero_limit", .quoted, 0, "ignored"⟩,
  ⟨"short_text_unchanged", .text, 4, "a\nb"⟩,
  ⟨"quoted_at_exact_limit", .quoted, 4, "a\nbc"⟩,
  ⟨"text_odd_budget", .text, 5, "ABCDEFGHI"⟩,
  ⟨"quoted_control_characters", .quoted, 4, "\u0000\nMIDDLE\r\t"⟩,
  ⟨"quoted_multibyte_characters", .quoted, 3, "é雪狸水火"⟩,
  ⟨"byte_at_exact_limit", .bytes, 2, "é"⟩,
  ⟨"byte_slices_split_utf8", .bytes, 3, "é雪狸"⟩,
  ⟨"escaped_bytes", .bytes, 4, "\u0000\nMIDDLE\r\t"⟩,
]

private def diagnosticFixtureJson (fixture : DiagnosticFixture) : Json :=
  let fields (format : String) (head tail : Json) (omitted : Nat) := Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str s!"diagnostic_{fixture.id}"),
    ("diagnostic_preview", Json.mkObj [
      ("format", .str format), ("limit", toJson fixture.limit), ("source", .str fixture.source),
      ("head", head), ("tail", tail), ("omitted", toJson omitted)])]
  match fixture.format with
  | .bytes =>
    let plan := diagnosticPreview fixture.limit fixture.source.toUTF8.data.toList
    fields "bytes" (toJson (plan.head.map UInt8.toNat)) (toJson (plan.tail.map UInt8.toNat)) plan.omitted
  | mode =>
    let plan := diagnosticPreview fixture.limit fixture.source.toList
    fields (if mode == .text then "text" else "quoted")
      (.str (String.ofList plan.head)) (.str (String.ofList plan.tail)) plan.omitted

private def corpus (fields : List Fixture) : String :=
  let rows := (fixtures ++ fields ++ evidenceFixtures ++ statusFixtures ++ summaryFixtures ++
    lifecycleFixtures ++ processEvidenceFixtures ++ readbackFixtures ++ fileAdmissionFixtures).map fixtureJson
  String.join ((rows ++ captureFixtures.map captureFixtureJson ++ diagnosticFixtures.map diagnosticFixtureJson).map
    fun row => row.compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let .ok fields := fieldFixtures.mapM fieldFixture | do
    IO.eprintln "invalid JSON member name in a field fixture"
    return 2
  let .ok variants := variantFixtures.mapM variantFixture | do
    IO.eprintln "invalid JSON member name in a variant fixture"
    return 2
  for (name, values) in configFixtures do
    if observe (configFixture name values) != standardValues values then
      IO.eprintln s!"value-token classification disagrees with the JSON parser: {name}"
      return 2
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path (corpus (fields ++ variants)); return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus (fields ++ variants) then return 0
    IO.eprintln s!"stale smoke report wire corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    unless parsesRecords "{\"x\":\"a\\\"b\",\"\\u0078\":1}" &&
        !parsesRecords "{\"x\":0,\"x\":[1,]}" do
      IO.eprintln "duplicate keys masked a JSON syntax error or rejected a valid record"
      return 2
    for fixture in diagnosticFixtures do
      let length := if fixture.format == .bytes then fixture.source.utf8ByteSize else fixture.source.length
      if fixture.limit < length then
        let unchecked := diagnosticPreview length (List.replicate length ())
        unless fixture.limit < unchecked.head.length && unchecked.omitted == 0 do
          IO.eprintln s!"unbounded diagnostic preview did not retain oversized input: {fixture.id}"
          return 2
        IO.println s!"unbounded_smoke_diagnostic: {fixture.id}"
    for fixture in captureFixtures.filter (fun fixture =>
        (outputCapture fixture.limit fixture.chunks).overflow.isSome) do
      let collected := outputCapture fixture.limit fixture.chunks false
      unless collected.overflow.isNone &&
          (fixture.limit < collected.stdoutBytes || fixture.limit < collected.stderrBytes) do
        IO.eprintln s!"unchecked capture did not preserve over-limit bytes: {fixture.id}"
        return 2
      IO.println s!"unbounded_smoke_capture: {fixture.id}"
    for fixture in fileAdmissionFixtures do
      let plan := fixture.fileAdmission.getD {}
      let observed := observeReportFile plan
      if plan.opened == .fifo || plan.opened == .symlinkToFifo then
        unless observed == .nonRegular && observeReportFile plan true == .waitingForWriter do
          IO.eprintln s!"blocking open did not wait for a FIFO writer: {fixture.id}"
          return 2
        IO.println s!"blocking_report_open: {fixture.id}"
      if plan.replacement.isSome then
        if observed == observeReportFile plan false true then
          IO.eprintln s!"reopening the report path did not affect file admission: {fixture.id}"
          return 2
        IO.println s!"report_reopened_after_admission: {fixture.id}"
    for fixture in readbackFixtures.filter (fun fixture => !observe fixture) do
      unless observe fixture (skipReadback := true) do
        IO.eprintln s!"skipping native readback did not accept an invalid fixture: {fixture.id}"
        return 2
      IO.println s!"unchecked_native_readback: {fixture.id}"
    for fixture in readbackFixtures.filter (fun fixture =>
        fixture.readback.any (·.replacement.isSome)) do
      if observe fixture == observe fixture (reopenProducer := true) then
        IO.eprintln s!"reopening the producer path did not affect acceptance: {fixture.id}"
        return 2
      IO.println s!"reopened_report_path: {fixture.id}"
    for fixture in processEvidenceFixtures.filter (·.invalidProcessEvidence) do
      unless observe fixture (ignoreProcessEvidence := true) && !observe fixture do
        IO.eprintln s!"ignoring process evidence did not accept an invalid fixture: {fixture.id}"
        return 2
      IO.println s!"unchecked_process_evidence: {fixture.id}"
    for fixture in lifecycleFixtures.filter (·.invalidLifecycle) do
      unless observe fixture (ignoreLifecycle := true) && !observe fixture do
        IO.eprintln s!"ignoring lifecycle checks did not accept an invalid fixture: {fixture.id}"
        return 2
      IO.println s!"unchecked_report_lifecycle: {fixture.id}"
    for fixture in (statusFixtures ++ summaryFixtures).filter (fun fixture =>
        fixture.invalidStatus || fixture.invalidSummary) do
      unless observe fixture (ignoreResult := true) && !observe fixture do
        IO.eprintln s!"ignoring the result projection did not accept an invalid fixture: {fixture.id}"
        return 2
      IO.println s!"unchecked_report_result: {fixture.id}"
    for fixture in evidenceFixtures.filter (·.invalidEvidence) do
      unless observe fixture (ignoreEvidence := true) && !observe fixture do
        IO.eprintln s!"ignoring execution evidence did not accept an invalid fixture: {fixture.id}"
        return 2
      IO.println s!"unchecked_outcome_payload: {fixture.id}"
    for fixture in variants.filter (·.invalidVariant) do
      unless observe fixture (allowInvalidVariant := true) && !observe fixture do
        IO.eprintln s!"partial variant matching did not accept a malformed object: {fixture.id}"
        return 2
      IO.println s!"partial_match_accepts_invalid_variant: {fixture.id}"
    for fixture in fields.filter (·.duplicateCheckedField) do
      unless observe fixture (allowDuplicates := true) && !observe fixture do
        IO.eprintln s!"last-wins decoding did not admit a duplicate field: {fixture.id}"
        return 2
      IO.println s!"last_wins_accepts_duplicate_field: {fixture.id}"
    let some falseAcceptance := fixtures.find? (fun fixture => observe fixture true && !observe fixture) | do
      IO.eprintln "normalizing stdout did not hide a byte mismatch"
      return 2
    let some falseRejection := fixtures.find? (fun fixture => !observe fixture true && observe fixture) | do
      IO.eprintln "normalizing stdout did not reject identical bytes"
      return 2
    let some wrongBoundary := fixtures.find? (fun fixture => observe fixture false true && !observe fixture) | do
      IO.eprintln "Unicode line splitting did not accept a misplaced separator"
      return 2
    let some brokenString := fixtures.find? (fun fixture => !observe fixture false true && observe fixture) | do
      IO.eprintln "Unicode line splitting did not break a JSON string"
      return 2
    let some skippedRecord := blankFixtures.find? (fun fixture =>
        observe fixture (unicodeBlank := true) && !observe fixture) | do
      IO.eprintln "Unicode blank filtering did not skip an invalid record"
      return 2
    for (name, values) in configFixtures.filter (fun fixture => !standardValues fixture.2) do
      -- Substitute only the explicitly marked tokens for the legacy syntax check.
      -- The bytes checked against the report still contain the original tokens.
      let original := configFixture name values
      let syntaxWitness := configFixture name values true
      unless accepts original.stdout.toUTF8.data.toList (frame original) original.completedRun &&
          parsesRecords syntaxWitness.stdout && !observe original do
        IO.eprintln s!"permissive JSON parsing did not admit a bare constant: {name}"
        return 2
      IO.println s!"permissive_json_accepts_bare_constant: {name}"
    let oldAccepts := fun fixture => observe fixture false false true && !observe fixture
    let some coercedSummary := exitFixtures.find? (fun fixture => oldAccepts fixture &&
        !successfulExitCode fixture.summaryExit) | do
      IO.eprintln "unchecked exit codes did not accept a coerced summary value"
      return 2
    let some oversizedMutant := exitFixtures.find? (fun fixture => oldAccepts fixture &&
        !conclusiveExitCode fixture.mutantExit) | do
      IO.eprintln "unchecked exit codes did not accept an invalid mutant termination"
      return 2
    IO.println s!"normalization_accepts_different_bytes: {falseAcceptance.id}"
    IO.println s!"normalization_rejects_identical_bytes: {falseRejection.id}"
    IO.println s!"unicode_splitting_accepts_misplaced_separator: {wrongBoundary.id}"
    IO.println s!"unicode_splitting_rejects_valid_string: {brokenString.id}"
    IO.println s!"unicode_blank_filtering_skips_invalid_record: {skippedRecord.id}"
    IO.println s!"python_coercion_accepts_invalid_summary: {coercedSummary.id}"
    IO.println s!"unchecked_exit_accepts_invalid_mutant: {oversizedMutant.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_smoke_report_wire --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SmokeReportWireAuditMain

def main := ReleaseOracle.Cli.SmokeReportWireAuditMain.main
