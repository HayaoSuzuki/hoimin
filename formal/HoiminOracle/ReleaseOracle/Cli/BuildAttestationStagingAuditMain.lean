import ReleaseOracle.BuildAttestationStagingModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.BuildAttestationStagingAuditMain

open ReleaseOracle.BuildAttestationStaging

private structure WorkflowFixture where
  id : String
  openOK : Bool := true
  remaining : Option Nat := none
  initialBytes : Nat := 0
  platform : Option String := none
  runAttempt : Nat := 1

private structure Fixture where
  id : String
  attempt : Attempt
  workflow : List WorkflowFixture := []

private def fileCount : Nat := 6

private def normal : Attempt := ⟨false, true, .created, List.replicate fileCount .copied, true, true, true⟩

private def faultyEntry (fault : Transfer) : List Transfer :=
  fault :: List.replicate (fileCount - 1) .copied

private def tagLine := "tag=v1.2.3\n"

-- The replay substitutes the SHA of its local tagged commit for the Z characters.
private def outputPayload (runAttempt : Nat := 1) : String :=
  let commit := String.ofList (List.replicate 40 'Z')
  let artifact : ArtifactName := ⟨123, runAttempt, commit⟩
  tagLine ++ s!"commit={commit}\nartifact={artifact.render}\n"

private def fixtures : List Fixture := [
  { id := "existing_output", attempt := { normal with occupiedAtCheck := true } },
  { id := "signature_rejected", attempt := { normal with verified := false } },
  { id := "contender_survives_signature_rejection", attempt := { normal with verified := false, claim := .occupied } },
  { id := "destination_claim_lost", attempt := { normal with claim := .occupied } },
  { id := "destination_claim_denied", attempt := { normal with claim := .denied } },
  { id := "missing_file", attempt := { normal with transfers := faultyEntry .failedBeforeWrite } },
  { id := "prefix_file", attempt := { normal with transfers := faultyEntry .failedWithPrefix } },
  { id := "file_metadata_error", attempt := { normal with transfers := faultyEntry .failedAfterBytes } },
  { id := "draft_digest_mismatch", attempt := { normal with draftVerified := false } },
  { id := "destination_cleanup_denied_after_partial_copy",
    attempt := { normal with transfers := faultyEntry .failedWithPrefix, discardOK := false } },
  { id := "destination_cleanup_denied_after_draft_digest_mismatch",
    attempt := { normal with draftVerified := false, discardOK := false } },
  { id := "cleanup_error", attempt := { normal with cleanupOK := false },
    workflow := [{ id := "cleanup_failure_leaves_files_without_outputs" }] },
  { id := "copy_and_cleanup_error", attempt := { normal with transfers := faultyEntry .failedWithPrefix, cleanupOK := false } },
  { id := "complete", attempt := normal, workflow := [
    { id := "appends_all_three_outputs" },
    { id := "rerun_appends_distinct_artifact_name", runAttempt := 2 },
    { id := "output_path_refuses_open", openOK := false },
    { id := "write_fails_before_first_byte", remaining := some 0, platform := some "linux" },
    { id := "first_append_exceeds_limit", remaining := some 0, initialBytes := tagLine.length,
      platform := some "darwin" },
    { id := "write_fails_after_first_line", remaining := some tagLine.length },
    { id := "write_fails_mid_commit", remaining := some (tagLine.length + "commit=".length + 4) },
    { id := "write_fails_before_final_newline", remaining := some ((outputPayload 1).length - 1) },
    { id := "exact_capacity_succeeds", remaining := some (outputPayload 1).length }
  ] }
]

private def claimName : Claim → String
  | .created => "created"
  | .occupied => "occupied"
  | .denied => "denied"

private def transferName : Transfer → String
  | .copied => "copied"
  | .failedBeforeWrite => "failed_before_write"
  | .failedWithPrefix => "failed_with_prefix"
  | .failedAfterBytes => "failed_after_bytes"

private def resultName : StageResult → String
  | .alreadyExists => "already_exists"
  | .validationFailed => "validation_failed"
  | .claimFailed => "claim_failed"
  | .copyFailed => "copy_failed"
  | .discardFailed => "discard_failed"
  | .cleanupFailed => "cleanup_failed"
  | .staged => "staged"

private def contentsName : Contents → String
  | .absent => "absent"
  | .prefix => "prefix"
  | .complete => "complete"

private def outputJson : Output → Lean.Json
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .foreign => Lean.Json.mkObj [("kind", .str "foreign")]
  | .owned entries => Lean.Json.mkObj [
      ("kind", .str "owned"), ("entries", Lean.toJson (entries.map contentsName))]

private def workflowJson (staged : Observation) (fixture : WorkflowFixture) : Lean.Json :=
  let observed := appendOutputs staged (outputPayload fixture.runAttempt)
    fixture.openOK fixture.remaining fixture.initialBytes
  Lean.Json.mkObj [("id", .str fixture.id), ("open_ok", Lean.toJson fixture.openOK),
    ("run_attempt", Lean.toJson fixture.runAttempt),
    ("remaining", Lean.toJson fixture.remaining), ("platform", Lean.toJson fixture.platform), ("expected", Lean.Json.mkObj [
      ("append_attempted", Lean.toJson observed.appendAttempted),
      ("appended", .str observed.retained), ("success", Lean.toJson observed.success),
      ("upload_allowed", Lean.toJson (prepare staged observed.success .acknowledged == .ready))])]

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  let attempt := fixture.attempt
  let observation := stage fileCount attempt
  let atomic := stageAtomically fileCount attempt
  let fields := [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("occupied_at_check", Lean.toJson attempt.occupiedAtCheck), ("verified", Lean.toJson attempt.verified),
    ("claim", .str (claimName attempt.claim)), ("transfers", Lean.toJson (attempt.transfers.map transferName)),
    ("draft_verified", Lean.toJson attempt.draftVerified),
    ("cleanup_ok", Lean.toJson attempt.cleanupOK), ("discard_ok", Lean.toJson attempt.discardOK),
    ("expected", Lean.Json.mkObj [
      ("result", .str (resultName observation.result)), ("output", outputJson observation.output)]),
    ("atomic_expected", Lean.Json.mkObj [
      ("result", .str (resultName atomic.result)), ("output", outputJson atomic.output)])]
  Lean.Json.mkObj <| if fixture.workflow.isEmpty then fields
    else fields ++ [("workflow", .arr (fixture.workflow.map (workflowJson observation)).toArray)]

private structure FileFixture where
  id : String
  verificationOnly : Bool
  checks : List FileCheckpoint

private def stageChecks (download : FileEntry := .regular) (selected : FileEntry := .vacant)
    (verifiedWheel : FileEntry := .regular) (sidecar : FileEntry := .vacant)
    (copySource : FileEntry := .regular) (draftName : FileEntry := .vacant)
    (draftReadback : FileEntry := .regular) (relinkedBeforeAttributes : Bool := false) :
    List FileCheckpoint :=
  let attributes := if relinkedBeforeAttributes then FileEntry.linked else .regular
  let readback := if relinkedBeforeAttributes then FileEntry.linked else draftReadback
  [⟨.read, download, false⟩, ⟨.create, selected, false⟩, ⟨.read, verifiedWheel, false⟩,
   ⟨.create, sidecar, false⟩, ⟨.read, copySource, false⟩, ⟨.create, draftName, true⟩,
   ⟨.applyAttributes, attributes, true⟩, ⟨.read, readback, false⟩, ⟨.inspectDraft, readback, true⟩]

private def uploadChecks (sidecar : FileEntry := .regular) (wheel : FileEntry := .regular)
    (bundle : FileEntry := .vacant) : List FileCheckpoint :=
  [⟨.read, sidecar, false⟩, ⟨.read, wheel, false⟩, ⟨.create, bundle, false⟩]

private def soundStage : List FileCheckpoint := stageChecks

private def fileFixtures : List FileFixture := [
  ⟨"stage_clean", false, soundStage⟩,
  ⟨"downloaded_bundle_fifo", false, stageChecks (download := .fifo)⟩,
  ⟨"verified_wheel_fifo", false, stageChecks (verifiedWheel := .fifo)⟩,
  ⟨"copy_source_fifo", false, stageChecks (copySource := .fifo)⟩,
  ⟨"occupied_selected_bundle", false, stageChecks (selected := .linked)⟩,
  ⟨"occupied_sidecar", false, stageChecks (sidecar := .linked)⟩,
  ⟨"occupied_draft", false, stageChecks (draftName := .linked)⟩,
  ⟨"linked_draft_readback", false, stageChecks (draftReadback := .linked)⟩,
  ⟨"draft_relinked_before_attributes", false, stageChecks (relinkedBeforeAttributes := true)⟩,
  ⟨"upload_clean", true, uploadChecks⟩,
  ⟨"upload_sidecar_fifo", true, uploadChecks (sidecar := .fifo)⟩,
  ⟨"upload_wheel_fifo", true, uploadChecks (wheel := .fifo)⟩,
  ⟨"upload_occupied_bundle", true, uploadChecks (bundle := .linked)⟩
]

private def FileFixture.observe (fixture : FileFixture)
    (policy : FilePolicy := guardedFiles) : FileObservation :=
  observeFiles policy fixture.verificationOnly true fixture.checks

private def FileFixture.json (fixture : FileFixture) : Lean.Json :=
  let observed := fixture.observe
  let retryNeedsRepair := observed.stageRetained &&
    !(retryFiles observed false soundStage true).accepted &&
    (retryFiles observed true soundStage true).accepted
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str fixture.id), ("file_access", Lean.toJson true),
    ("expected", Lean.Json.mkObj [
      ("accepted", Lean.toJson observed.accepted), ("published", Lean.toJson observed.published),
      ("stage_retained", Lean.toJson observed.stageRetained),
      ("waiting", Lean.toJson observed.waiting), ("peer_changed", Lean.toJson observed.peerChanged),
      ("retry_needs_repair", Lean.toJson retryNeedsRepair)])]

private def corpus : String :=
  String.join ((fixtures.map Fixture.json ++ fileFixtures.map FileFixture.json).map (·.compress ++ "\n"))

private def variants : List (String × (Attempt → Observation)) := [
  ("trust_complete_bytes", fun attempt =>
    let observation := stage fileCount attempt
    if observation.output == .owned (List.replicate fileCount .complete) && attempt.cleanupOK then
      { observation with result := .staged }
    else observation),
  ("reuse_destination", fun attempt =>
    stage fileCount { attempt with occupiedAtCheck := false, claim := .created }),
  ("keeps_destination_after_copy_error", fun attempt =>
    stage fileCount { attempt with discardOK := false }),
  ("stop_at_first_copy_error", fun attempt =>
    let first := attempt.transfers.takeWhile (· == .copied)
    stage fileCount { attempt with transfers := first ++ (attempt.transfers.drop first.length).take 1 }),
  ("ignore_cleanup_failure", fun attempt => stage fileCount { attempt with cleanupOK := true })
]

private def fileVariants : List (String × FilePolicy) := [
  ("wait_for_fifo_writer", { nonblockingRead := false }),
  ("truncate_occupied_file", { exclusiveCreate := false }),
  ("publish_linked_draft", { singleLinkDraft := false }),
  ("apply_attributes_to_replacement_path", { attributesByDescriptor := false })
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale attestation staging corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture => variant fixture.attempt != stage fileCount fixture.attempt) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed attestation staging variant: {name}"
        return 2
    let complete := stage fileCount normal
    let truncated := appendOutputs complete (outputPayload 1) true (some 22)
    if prepare complete truncated.success .acknowledged == prepare complete true .acknowledged then
      IO.eprintln "missed variant that treats a partial append as success"
      return 2
    IO.println "trust_partial_output: write_fails_mid_commit"
    if outputPayload 1 == outputPayload 2 then
      IO.eprintln "missed variant that reuses an artifact name on rerun"
      return 2
    IO.println "reuse_previous_artifact_name: rerun_appends_distinct_artifact_name"
    for (name, variant) in fileVariants do
      if let some witness := fileFixtures.find? (fun fixture => fixture.observe variant != fixture.observe) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed attestation file variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_build_attestation_staging --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.BuildAttestationStagingAuditMain

def main := ReleaseOracle.Cli.BuildAttestationStagingAuditMain.main
