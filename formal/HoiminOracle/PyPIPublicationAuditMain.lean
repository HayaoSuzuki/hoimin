import HoiminOracle.PyPIPublicationModel
import Lean.Data.Json

open HoiminOracle
open HoiminOracle.PyPIPublication (Decision Index Stage advance)
open Lean (Json toJson)

private inductive JobResult | success | failure | cancelled | skipped
  deriving DecidableEq

private inductive IndexReply | present | absent | incomplete

private structure IndexPlan where
  inspection : IndexReply := .present
  outputOK : Bool := true
  publisher : JobResult := .success
  verification : IndexReply := .present

private structure Fixture where
  id : String
  preparation : JobResult := .success
  cancelled : Bool := false
  production : Bool := true
  test : IndexPlan := {}
  live : IndexPlan := {}

private def fixtures : List Fixture := [
  { id := "existing_release_skips_upload_steps_and_verifies_both_indexes" },
  { id := "absent_release_uploads_then_verifies_both_indexes", test := { inspection := .absent },
    live := { inspection := .absent } },
  { id := "successful_inspection_cannot_replace_test_index_verification", test := { verification := .incomplete } },
  { id := "production_requires_opt_in_even_after_test_verification", production := false },
  { id := "incomplete_test_index_during_inspection_blocks_upload", test := { inspection := .incomplete } },
  { id := "inspection_output_failure_blocks_upload", test := { inspection := .absent, outputOK := false } },
  { id := "test_upload_failure_blocks_verification", test := { inspection := .absent, publisher := .failure } },
  { id := "skipped_upload_job_blocks_verification_even_for_existing_release", test := { publisher := .skipped } },
  { id := "cancelled_upload_job_blocks_verification_even_for_existing_release", test := { publisher := .cancelled } },
  { id := "failed_preparation_skips_both_indexes", preparation := .failure },
  { id := "cancelled_workflow_skips_first_inspection", cancelled := true },
  { id := "production_verify_can_fail_after_an_upload", live := { inspection := .absent, verification := .absent } }
]

private structure IndexObserved where
  inspection : JobResult := .skipped
  published : String := ""
  publisher : JobResult := .skipped
  uploadAttempted : Bool := false
  verification : JobResult := .skipped
  deriving DecidableEq

private def inspectionResult : IndexReply → PyPIPropagation.Result
  | .present => .verified | .absent => .absent | .incomplete => .failed .invalidPublication

private def verificationResult : IndexReply → PyPIPropagation.Result
  | .present => .verified | .absent => .failed .releaseMissing | .incomplete => .failed .invalidPublication

private def checkIndex (production : Bool) (index : Index) (plan : IndexPlan)
    (forceVerify := false) : IndexObserved × Stage :=
  let reply := if plan.outputOK then inspectionResult plan.inspection else .failed .invalidPublication
  match advance production (.inspect index) (.inspected reply) with
  | some (.publish _ decision) =>
    let published := if decision = .upload then "published=false\n" else "published=true\n"
    let attempted := decision == .upload && (plan.publisher == .success || plan.publisher == .failure)
    let shell : IndexObserved := ⟨.success, published, plan.publisher, attempted, .skipped⟩
    let publisher := if plan.publisher = .success then
      (if decision = .upload then PyPIPublication.Result.completed else .reused)
      else .requestFailed
    if forceVerify || (advance production (.publish index decision) (.publisherExited publisher) == some (.verify index)) then
      let result := verificationResult plan.verification
      let verified := if result = .verified then JobResult.success else .failure
      ({ shell with verification := verified }, (advance production (.verify index) (.verified result)).getD .failed)
    else (shell, .failed)
  | _ => ({ inspection := .failure }, .failed)

private def evaluate (fixture : Fixture) (inspectionCountsAsVerification := false) (forceVerify := false) :
    IndexObserved × IndexObserved :=
  if fixture.preparation ≠ .success || fixture.cancelled then ({}, {})
  else
    let (test, stage) := checkIndex fixture.production .testPyPI fixture.test forceVerify
    let production := stage == .inspect .production ||
      (inspectionCountsAsVerification && fixture.production && test.published == "published=true\n")
    (test, if production then (checkIndex true .production fixture.live).1 else {})

private def jobName : JobResult → String
  | .success => "success" | .failure => "failure" | .cancelled => "cancelled" | .skipped => "skipped"

private def replyName : IndexReply → String
  | .present => "present" | .absent => "absent" | .incomplete => "incomplete"

private def planJson (plan : IndexPlan) : Json := Json.mkObj [
  ("inspection", .str (replyName plan.inspection)), ("output_ok", toJson plan.outputOK),
  ("publisher", .str (jobName plan.publisher)), ("verification", .str (replyName plan.verification))]

private def indexJson (observed : IndexObserved) : Json := Json.mkObj [
  ("inspection", .str (jobName observed.inspection)), ("published", .str observed.published),
  ("publisher", .str (jobName observed.publisher)), ("upload_attempted", toJson observed.uploadAttempted),
  ("verification", .str (jobName observed.verification))]

private def corpus : String := String.join <| fixtures.map fun fixture =>
  let (test, live) := evaluate fixture
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("preparation", .str (jobName fixture.preparation)), ("cancelled", toJson fixture.cancelled),
    ("production", toJson fixture.production), ("test", planJson fixture.test), ("live", planJson fixture.live),
    ("expected", Json.mkObj [("test", indexJson test), ("live", indexJson live)])]).compress ++ "\n"

private def variants : List (String × (Fixture → IndexObserved × IndexObserved)) := [
  ("uses_inspection_in_place_of_post_publish_verification", fun fixture => evaluate fixture true),
  ("verifies_after_unsuccessful_publisher", fun fixture => evaluate fixture false true),
  ("ignores_inspection_output_failure", fun fixture => evaluate { fixture with test := { fixture.test with outputOK := true } })
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI publication corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, broken) in variants do
      let some fixture := fixtures.find? (fun fixture => broken fixture != evaluate fixture) | do
        IO.eprintln s!"missed PyPI publication variant: {name}"
        return 2
      IO.println s!"{name}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_publication --output PATH | --check PATH | --sensitivity"
    return 2
