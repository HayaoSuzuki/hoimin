import HoiminOracle.BuildAttestationStagingModel
import Lean.Data.Json

open HoiminOracle.BuildAttestationStaging

private structure Fixture where
  id : String
  attempt : Attempt

private def fileCount : Nat := 6

private def normal : Attempt := ⟨false, true, .created, List.replicate fileCount .copied, true, true⟩

private def faultyEntry (fault : Transfer) : List Transfer :=
  fault :: List.replicate (fileCount - 1) .copied

private def fixtures : List Fixture := [
  ⟨"existing_output", { normal with occupiedAtCheck := true }⟩,
  ⟨"signature_rejected", { normal with verified := false }⟩,
  ⟨"contender_survives_signature_rejection", { normal with verified := false, claim := .occupied }⟩,
  ⟨"destination_claim_lost", { normal with claim := .occupied }⟩,
  ⟨"destination_claim_denied", { normal with claim := .denied }⟩,
  ⟨"missing_file", { normal with transfers := faultyEntry .failedBeforeWrite }⟩,
  ⟨"prefix_file", { normal with transfers := faultyEntry .failedWithPrefix }⟩,
  ⟨"file_metadata_error", { normal with transfers := faultyEntry .failedAfterBytes }⟩,
  ⟨"directory_metadata_error", { normal with directoryAttributesOK := false }⟩,
  ⟨"cleanup_error", { normal with cleanupOK := false }⟩,
  ⟨"copy_and_cleanup_error", { normal with transfers := faultyEntry .failedWithPrefix, cleanupOK := false }⟩,
  ⟨"complete", normal⟩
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

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  let attempt := fixture.attempt
  let observation := stage fileCount attempt
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("occupied_at_check", Lean.toJson attempt.occupiedAtCheck), ("verified", Lean.toJson attempt.verified),
    ("claim", .str (claimName attempt.claim)), ("transfers", Lean.toJson (attempt.transfers.map transferName)),
    ("directory_attributes_ok", Lean.toJson attempt.directoryAttributesOK),
    ("cleanup_ok", Lean.toJson attempt.cleanupOK), ("expected", Lean.Json.mkObj [
      ("result", .str (resultName observation.result)), ("output", outputJson observation.output)])]

private def corpus : String := String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def variants : List (String × (Attempt → Observation)) := [
  ("trust_complete_bytes", fun attempt =>
    let observation := stage fileCount attempt
    if observation.output == .owned (List.replicate fileCount .complete) && attempt.cleanupOK then
      { observation with result := .staged }
    else observation),
  ("reuse_destination", fun attempt =>
    stage fileCount { attempt with occupiedAtCheck := false, claim := .created }),
  ("stop_at_first_copy_error", fun attempt =>
    let first := attempt.transfers.takeWhile (· == .copied)
    stage fileCount { attempt with transfers := first ++ (attempt.transfers.drop first.length).take 1 }),
  ("ignore_cleanup_failure", fun attempt => stage fileCount { attempt with cleanupOK := true })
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
    return 0
  | _ =>
    IO.eprintln "usage: generate_build_attestation_staging --output PATH | --check PATH | --sensitivity"
    return 2
