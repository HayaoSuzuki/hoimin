import ReleaseOracle.PyPIPublicationModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIPublicationAuditMain

open ReleaseOracle
open ReleaseOracle.PyPIPublication (Decision Index Stage advance)
open Lean (Json toJson)

private inductive JobResult | success | failure | cancelled | skipped
  deriving DecidableEq

private inductive IndexReply | present | absent | incomplete
private inductive UploadReply | accepted | duplicate | error

private structure IndexPlan where
  inspection : IndexReply := .present
  outputOK : Bool := true
  publisher : JobResult := .success
  uploadReply : UploadReply := .accepted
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
  { id := "test_artifact_download_failure_blocks_verification", test := { inspection := .absent, publisher := .failure } },
  { id := "stale_absence_duplicate_reuses_only_after_full_verification",
    test := { inspection := .absent, uploadReply := .duplicate } },
  { id := "lost_last_reply_reconciles_complete_publication",
    test := { inspection := .absent, uploadReply := .error } },
  { id := "partial_test_upload_after_error_blocks_production",
    test := { inspection := .absent, uploadReply := .error, verification := .incomplete } },
  { id := "skipped_upload_job_blocks_verification_even_for_existing_release", test := { publisher := .skipped } },
  { id := "cancelled_upload_job_blocks_verification_even_for_existing_release", test := { publisher := .cancelled } },
  { id := "failed_preparation_skips_both_indexes", preparation := .failure },
  { id := "cancelled_workflow_skips_first_inspection", cancelled := true },
  { id := "production_verify_can_fail_after_an_upload", live := { inspection := .absent, verification := .absent } },
  { id := "production_transport_error_without_visible_release_fails_verification",
    live := { inspection := .absent, uploadReply := .error, verification := .absent } }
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

private def uploadResult : UploadReply → PyPIPublication.Result
  | .accepted => .completed | .duplicate => .duplicate | .error => .requestFailed

private def checkIndex (production : Bool) (index : Index) (plan : IndexPlan)
    (forceVerify := false) (reconcile := true) : IndexObserved × Stage :=
  let reply := if plan.outputOK then inspectionResult plan.inspection else .failed .invalidPublication
  match advance production (.inspect index) (.inspected reply) with
  | some (.publish _ decision) =>
    let published := if decision = .upload then "published=false\n" else "published=true\n"
    let attempted := decision == .upload && plan.publisher == .success
    let result := if decision = .upload then uploadResult plan.uploadReply else .reused
    let exitStatus := if attempted && !reconcile && result != .completed then JobResult.failure else plan.publisher
    let shell : IndexObserved := ⟨.success, published, exitStatus, attempted, .skipped⟩
    let publisher := if exitStatus = .success then PyPIPublication.PublisherExit.finished result else .jobFailed
    if forceVerify || (advance production (.publish index decision) (.publisherExited publisher) == some (.verify index)) then
      let result := verificationResult plan.verification
      let verified := if result = .verified then JobResult.success else .failure
      ({ shell with verification := verified }, (advance production (.verify index) (.verified result)).getD .failed)
    else (shell, .failed)
  | _ => ({ inspection := .failure }, .failed)

private def evaluate (fixture : Fixture) (inspectionCountsAsVerification := false)
    (forceVerify := false) (reconcile := true) :
    IndexObserved × IndexObserved :=
  if fixture.preparation ≠ .success || fixture.cancelled then ({}, {})
  else
    let (test, stage) := checkIndex fixture.production .testPyPI fixture.test forceVerify reconcile
    let production := stage == .inspect .production ||
      (inspectionCountsAsVerification && fixture.production && test.published == "published=true\n")
    (test, if production then (checkIndex true .production fixture.live forceVerify reconcile).1 else {})

private def jobName : JobResult → String
  | .success => "success" | .failure => "failure" | .cancelled => "cancelled" | .skipped => "skipped"

private def replyName : IndexReply → String
  | .present => "present" | .absent => "absent" | .incomplete => "incomplete"

private def uploadReplyName : UploadReply → String
  | .accepted => "accepted" | .duplicate => "duplicate" | .error => "error"

private def planJson (plan : IndexPlan) : Json := Json.mkObj [
  ("inspection", .str (replyName plan.inspection)), ("output_ok", toJson plan.outputOK),
  ("publisher", .str (jobName plan.publisher)), ("upload_reply", .str (uploadReplyName plan.uploadReply)),
  ("verification", .str (replyName plan.verification))]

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
  ("verifies_after_publisher_job_failure", fun fixture => evaluate fixture false true),
  ("uses_upload_reply_instead_of_index_verification", fun fixture => evaluate fixture false false false),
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

end ReleaseOracle.Cli.PyPIPublicationAuditMain

def main := ReleaseOracle.Cli.PyPIPublicationAuditMain.main
