import HoiminOracle.PyPIArtifactHandoffModel
import Lean.Data.Json

open HoiminOracle.PyPIArtifactHandoff
open Lean (Json toJson)

private structure Fixture where
  id : String
  digest : Digest := .matches
  layout : Layout := .complete
  visible : Bool := false

private def fixtures : List Fixture := [
  { id := "complete_archive_and_absent_release" },
  { id := "complete_archive_and_existing_release", visible := true },
  { id := "matching_archive_with_missing_wheel_and_absent_release", layout := .missingWheel },
  { id := "matching_archive_with_missing_wheel_and_existing_release", layout := .missingWheel, visible := true },
  { id := "matching_archive_with_missing_local_attestation_and_absent_release", layout := .missingAttestation },
  { id := "matching_archive_with_missing_local_attestation_and_existing_release", layout := .missingAttestation,
    visible := true },
  { id := "unexpected_wheel_platform_and_absent_release", layout := .wrongPlatform },
  { id := "extra_source_distribution_and_absent_release", layout := .extraDistribution },
  { id := "different_digest_leaves_extracted_files_without_admitting_inspection", digest := .mismatches },
  { id := "missing_archive_digest_does_not_block_extraction", digest := .missing, layout := .missingWheel },
  { id := "missing_named_artifact_blocks_before_download", digest := .notFound }
]

private def digestName : Digest → String
  | .matches => "matches" | .mismatches => "mismatches" | .missing => "missing" | .notFound => "not_found"

private def layoutName : Layout → String
  | .complete => "complete" | .missingWheel => "missing_wheel" | .missingAttestation => "missing_attestation"
  | .wrongPlatform => "wrong_platform" | .extraDistribution => "extra_distribution"

private def statusName : Status → String
  | .downloaded => "downloaded" | .digestError => "digest_error" | .notFound => "not_found"

private def inspectionName : Inspection → String
  | .blocked => "blocked" | .absent => "absent" | .verified => "verified" | .stagedWheelCount => "staged_wheel_count"
  | .invalidUploadLayout => "invalid_upload_layout"

private def entryName : Entry → String
  | .wheel index => s!"wheel:{index}" | .attestation index => s!"attestation:{index}" | .unexpected => "unexpected"

private def outputJson (download : Download) (inspection : Inspection) : Json := Json.mkObj [
  ("download", .str (statusName download.status)), ("entries", toJson (download.entries.map entryName)),
  ("reports_output", toJson download.reportsOutput), ("requested", toJson download.requested),
  ("inspection", .str (inspectionName inspection)), ("upload_eligible", toJson (uploadEligible inspection))]

private def observe (fixture : Fixture) : Json :=
  let actual := receive fixture.digest fixture.layout
  outputJson actual (inspect actual fixture.visible)

private def corpus : String := String.join <| fixtures.map fun fixture =>
  let actual := receive fixture.digest fixture.layout
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("digest", .str (digestName fixture.digest)), ("layout", .str (layoutName fixture.layout)),
    ("visible", toJson fixture.visible), ("before_layout_check", observe fixture),
    ("expected", outputJson actual (inspectWithUploadLayoutCheck actual fixture.visible))]).compress ++ "\n"

private def variants : List (String × (Fixture → Json)) := [
  ("continue_on_digest_mismatch", fun fixture =>
    if fixture.digest = .mismatches then observe { fixture with digest := .matches } else observe fixture),
  ("reject_missing_digest", fun fixture =>
    if fixture.digest = .missing then observe { fixture with digest := .mismatches } else observe fixture),
  ("assume_inspection_always_checks_local_wheel_count", fun fixture =>
    let actual := receive fixture.digest fixture.layout
    if actual.status = .downloaded ∧ wheelCount actual.entries ≠ 3 then outputJson actual .stagedWheelCount
    else observe fixture)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI artifact handoff corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, broken) in variants do
      let some fixture := fixtures.find? (fun fixture => broken fixture != observe fixture) | do
        IO.eprintln s!"missed PyPI artifact handoff variant: {label}"
        return 2
      IO.println s!"{label}: {fixture.id}"
    let guards : List (String × (Download → Bool → Inspection)) := [
      ("guard_checks_only_wheel_count", fun download visible =>
        let observed := inspect download visible
        if observed = .absent && wheelCount download.entries != 3 then .invalidUploadLayout else observed),
      ("guard_accepts_six_entries_without_matching_platforms", fun download visible =>
        let observed := inspect download visible
        if observed = .absent && download.entries.length = 6 then .absent
        else inspectWithUploadLayoutCheck download visible),
      ("guard_requires_local_attestations_to_reuse_a_verified_release", fun download visible =>
        let observed := inspect download visible
        if observed = .verified && !uploadLayoutValid download.entries then .invalidUploadLayout
        else inspectWithUploadLayoutCheck download visible)
    ]
    for (label, broken) in guards do
      let some fixture := fixtures.find? (fun fixture =>
          let download := receive fixture.digest fixture.layout
          broken download fixture.visible != inspectWithUploadLayoutCheck download fixture.visible) | do
        IO.eprintln s!"missed PyPI upload layout variant: {label}"
        return 2
      IO.println s!"{label}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_artifact_handoff --output PATH | --check PATH | --sensitivity"
    return 2
