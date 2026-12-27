import ReleaseOracle.PyPIUploadTransportModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIUploadTransportAuditMain

open ReleaseOracle
open ReleaseOracle.PyPIUploadTransport
open Lean (Json toJson)

private inductive LastWheel | present | absent | orphanAttestation
  deriving DecidableEq

private structure Fixture where
  id : String
  existing : List Nat := []
  first : List Effect := []
  second : List Effect := []
  third : List Effect := []
  finalInput : LocalInput := .complete
  lastWheel : LastWheel := .present

private def fixtures : List Fixture := [
  { id := "all_wheels_accepted" },
  { id := "two_wheels_upload_when_third_wheel_and_proof_are_missing", lastWheel := .absent },
  { id := "orphan_build_proof_does_not_block_two_wheel_upload", lastWheel := .orphanAttestation },
  { id := "transient_503_resends_the_same_wheel", first := [.unavailable] },
  { id := "fifth_request_can_succeed", first := List.replicate 4 .unavailable },
  { id := "fifth_503_stops_the_batch", first := List.replicate 5 .unavailable },
  { id := "existing_first_wheel_stops_before_other_wheels", existing := [0] },
  { id := "existing_complete_release_stops_at_first_duplicate", existing := [0, 1, 2] },
  { id := "second_wheel_refused_after_first_was_stored", second := [.refused] },
  { id := "second_wheel_stored_503_then_duplicate_blocks_third", second := [.storedThenUnavailable] },
  { id := "final_wheel_stored_503_then_duplicate_leaves_all_wheels", third := [.storedThenUnavailable] },
  { id := "second_connection_error_before_store_leaves_first_wheel", second := [.lostBeforeStore] },
  { id := "final_connection_error_after_store_leaves_all_wheels", third := [.lostAfterStore] },
  { id := "last_wheel_invalid_metadata_blocks_all_uploads", finalInput := .invalidMetadata },
  { id := "last_wheel_invalid_description_blocks_all_uploads", finalInput := .invalidDescription },
  { id := "last_wheel_without_attestations_blocks_all_uploads", finalInput := .noAttestations },
  { id := "malformed_last_attestation_preserves_previous_upload", existing := [0], finalInput := .malformedAttestation },
  { id := "publish_only_sidecar_permits_upload_but_fails_fresh_inspection", finalInput := .publishOnly }
]

private def inputs (fixture : Fixture) : List LocalInput :=
  [.complete, .complete] ++ if fixture.lastWheel = .present then [fixture.finalInput] else []

private def evaluate (fixture : Fixture) (limit := requestLimit) : Observation :=
  let files := fixture.existing.foldl store (fun _ => none)
  let uploads := [(0, fixture.first), (1, fixture.second)] ++
    if fixture.lastWheel = .present then [(2, fixture.third)] else []
  uploadAfterPreparation limit files (inputs fixture) uploads

private def lastWheelName : LastWheel → String
  | .present => "present" | .absent => "absent" | .orphanAttestation => "orphan_attestation"

private def inputName : LocalInput → String
  | .complete => "complete" | .invalidMetadata => "invalid_metadata" | .invalidDescription => "invalid_description"
  | .noAttestations => "no_attestations" | .malformedAttestation => "malformed_attestation"
  | .publishOnly => "publish_only"

private def preparationName : Preparation → String
  | .checkRejected => "check_rejected" | .uploadRejected => "upload_rejected" | .ready => "ready"

private def effectName : Effect → String
  | .accepted => "accepted" | .refused => "refused" | .unavailable => "unavailable"
  | .storedThenUnavailable => "stored_then_unavailable"
  | .lostBeforeStore => "lost_before_store" | .lostAfterStore => "lost_after_store"

private def signalName : Signal → String
  | .accepted => "http_200" | .refused => "http_400_refused" | .duplicate => "http_400_duplicate"
  | .unavailable => "http_503" | .connectionError => "connection_error"

private def resultName : PyPIPublication.Result → String
  | .completed => "completed" | .reused => "reused" | .duplicate => "duplicate" | .requestFailed => "request_failed"

private def retained (observed : Observation) : List Nat :=
  [0, 1, 2].filter fun wheel => (observed.files wheel).isSome

private def nextInspection (fixture : Fixture) (observed : Observation) : String :=
  match retained observed with
  | [] => "absent"
  | [0, 1, 2] => if fixture.finalInput == .publishOnly && !fixture.existing.contains 2 then
      "invalid_attestations" else "verified"
  | _ => "incomplete"

private def outputJson (fixture : Fixture) (observed : Observation) : Json := Json.mkObj [
  ("preparation", .str (preparationName (prepare (inputs fixture)))),
  ("result", .str (resultName observed.result)), ("retained", toJson (retained observed)),
  ("requests", .arr (observed.requests.map (fun (wheel, signal) => Json.arr #[toJson wheel, .str (signalName signal)])).toArray),
  ("next_inspection", .str (nextInspection fixture observed))]

private def transportRows : String := String.join <| fixtures.map fun fixture =>
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("existing", toJson fixture.existing),
    ("final_input", .str (inputName fixture.finalInput)),
    ("last_wheel", .str (lastWheelName fixture.lastWheel)),
    ("replies", toJson ([fixture.first, fixture.second, fixture.third].map (·.map effectName))),
    ("expected", outputJson fixture (evaluate fixture))]).compress ++ "\n"

private inductive Evidence | verified | wrongDigest | missingProof
  deriving DecidableEq

private structure RepairFixture where
  id : String
  visible : List Nat := [0, 1]
  retained : List Nat := [0, 1]
  evidence : Evidence := .verified

private def repairFixtures : List RepairFixture := [
  { id := "repair_uploads_only_the_missing_wheel" },
  { id := "repair_complete_release_skips_transmission", visible := [0, 1, 2], retained := [0, 1, 2] },
  { id := "repair_refuses_an_existing_wrong_digest", evidence := .wrongDigest },
  { id := "repair_refuses_an_existing_missing_proof", evidence := .missingProof },
  { id := "repair_refuses_an_unexpected_file", visible := [0, 1, 3], retained := [0, 1, 3] },
  { id := "repair_stale_listing_refuses_a_duplicate_submission", retained := [0, 1, 2] }
]

private def evidenceName : Evidence → String
  | .verified => "verified" | .wrongDigest => "wrong_digest" | .missingProof => "missing_proof"

private def repairObservation (fixture : RepairFixture) (verified : Nat → Bool) : Json :=
  let known := [0, 1, 2]
  let initial := fixture.retained.foldl store (fun _ => none)
  let plan := repairPlan known fixture.visible verified
  let observed := plan.bind fun missing => if missing.isEmpty then none
    else some (upload requestLimit initial (missing.map (fun wheel => (wheel, []))))
  let final := (observed.map (·.files)).getD initial
  Json.mkObj [("plan", toJson plan), ("upload", toJson (observed.map (resultName ∘ Observation.result))),
    ("requests", .arr (((observed.map (·.requests)).getD []).map
      (fun (wheel, signal) => Json.arr #[toJson wheel, .str (signalName signal)])).toArray),
    ("retained", toJson ((known ++ [3]).filter fun wheel => (final wheel).isSome))]

private def verifyExisting (fixture : RepairFixture) (wheel : Nat) : Bool :=
  wheel != 0 || fixture.evidence == .verified

private def repairRows : String := String.join <| repairFixtures.map fun fixture =>
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("repair", Json.mkObj [("visible", toJson fixture.visible), ("retained", toJson fixture.retained),
      ("evidence", .str (evidenceName fixture.evidence))]),
    ("expected", repairObservation fixture (verifyExisting fixture))]).compress ++ "\n"

private def corpus : String := transportRows ++ repairRows

private def variants : List (String × (Fixture → Observation)) := [
  ("stop_before_fifth_attempt", fun fixture => evaluate fixture 4),
  ("allow_sixth_attempt", fun fixture => evaluate fixture 6),
  ("retry_connection_exception", fun fixture =>
    let changed := fun replies => replies.map fun effect => match effect with
      | .lostBeforeStore => Effect.unavailable | .lostAfterStore => .storedThenUnavailable | other => other
    evaluate { fixture with first := changed fixture.first, second := changed fixture.second, third := changed fixture.third }),
  ("discard_files_on_failed_batch", fun fixture =>
    let result := evaluate fixture
    if result.result = .completed then result
    else { result with files := fixture.existing.foldl store (fun _ => none) }),
  ("upload_before_validating_the_last_wheel", fun fixture =>
    if prepare (inputs fixture) = .ready then evaluate fixture
    else
      let files := fixture.existing.foldl store (fun _ => none)
      let early := upload requestLimit files [(0, fixture.first), (1, fixture.second)]
      { early with result := .requestFailed }),
  ("requires_original_build_attestation_at_upload", fun fixture =>
    if fixture.finalInput = .publishOnly then evaluate { fixture with finalInput := .noAttestations }
    else evaluate fixture),
  ("rejects_an_unmatched_build_attestation", fun fixture =>
    if fixture.lastWheel = .orphanAttestation then
      { files := (fun _ => none), result := .requestFailed }
    else evaluate fixture)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI upload transport corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, broken) in variants do
      let some fixture := fixtures.find? (fun fixture =>
          outputJson fixture (broken fixture) != outputJson fixture (evaluate fixture)) | do
        IO.eprintln s!"missed PyPI upload transport variant: {name}"
        return 2
      IO.println s!"{name}: {fixture.id}"
    let some witness := repairFixtures.find? (fun fixture =>
        repairObservation fixture (fun _ => true) != repairObservation fixture (verifyExisting fixture)) | do
      IO.eprintln "missed PyPI repair variant: trust_listed_wheels_without_verifying"
      return 2
    IO.println s!"trust_listed_wheels_without_verifying: {witness.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_upload_transport --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.PyPIUploadTransportAuditMain

def main := ReleaseOracle.Cli.PyPIUploadTransportAuditMain.main
