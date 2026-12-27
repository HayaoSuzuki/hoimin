import ReleaseOracle.PyPIArtifactHandoffModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIArtifactHandoffAuditMain

open ReleaseOracle.PyPIArtifactHandoff
open Lean (Json toJson)

private structure Fixture where
  id : String
  digest : Digest := .matches
  layout : Layout := .complete
  visible : Bool := false
  proof : BuildEvidence := .valid

private def fixtures : List Fixture := [
  { id := "complete_archive_and_absent_release" },
  { id := "complete_archive_and_existing_release", visible := true },
  { id := "malformed_original_build_attestation_blocks_upload", proof := .malformed },
  { id := "proof_for_a_different_wheel_blocks_upload", proof := .wrongWheel },
  { id := "proof_for_different_bytes_blocks_upload", proof := .wrongDigest },
  { id := "publish_predicate_cannot_replace_original_build_proof", proof := .wrongPredicate },
  { id := "invalid_signature_blocks_upload", proof := .badSignature },
  { id := "wrong_build_commit_blocks_upload", proof := .wrongCommit },
  { id := "existing_release_uses_index_proofs", visible := true, proof := .malformed },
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

private def proofName : BuildEvidence → String
  | .valid => "valid" | .malformed => "malformed" | .wrongWheel => "wrong_wheel"
  | .wrongDigest => "wrong_digest" | .wrongPredicate => "wrong_predicate"
  | .badSignature => "bad_signature" | .wrongCommit => "wrong_commit"

private def evidence (fixture : Fixture) (platform : Nat) : BuildEvidence :=
  if platform = 2 then fixture.proof else .valid

private def statusName : Status → String
  | .downloaded => "downloaded" | .digestError => "digest_error" | .notFound => "not_found"

private def inspectionName : Inspection → String
  | .blocked => "blocked" | .absent => "absent" | .verified => "verified" | .stagedWheelCount => "staged_wheel_count"
  | .invalidUploadLayout => "invalid_upload_layout"
  | .invalidBuildAttestation => "invalid_build_attestation"

private def entryName : Entry → String
  | .wheel index => s!"wheel:{index}" | .attestation index => s!"attestation:{index}" | .unexpected => "unexpected"

private def outputJson (download : Download) (inspection : Inspection) : Json := Json.mkObj [
  ("download", .str (statusName download.status)), ("entries", toJson (download.entries.map entryName)),
  ("reports_output", toJson download.reportsOutput), ("requested", toJson download.requested),
  ("inspection", .str (inspectionName inspection)), ("upload_eligible", toJson (uploadEligible inspection))]

private def observe (fixture : Fixture) : Json :=
  let actual := receive fixture.digest fixture.layout
  outputJson actual (inspect actual fixture.visible)

private def deliveryCorpus : String := String.join <| fixtures.map fun fixture =>
  let actual := receive fixture.digest fixture.layout
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("digest", .str (digestName fixture.digest)), ("layout", .str (layoutName fixture.layout)),
    ("proof", .str (proofName fixture.proof)),
    ("visible", toJson fixture.visible), ("before_layout_check", observe fixture),
    ("expected", outputJson actual (inspectWithVerifiedBuilds actual fixture.visible (evidence fixture)))]).compress ++ "\n"

private def selectionJson : Identity.Selection → Json
  | .missingReceipt => Json.mkObj [("status", .str "missing_output"), ("requested", toJson ([] : List Nat))]
  | .unavailable => Json.mkObj [("status", .str "not_found"), ("requested", toJson ([] : List Nat))]
  | .selected id => Json.mkObj [("status", .str "downloaded"), ("requested", toJson [id])]

private def artifactJson (asset : Identity.Artifact) : Json :=
  Json.mkObj [("id", toJson asset.id), ("name", .str asset.name)]

private def identityCases : List (String × Option Nat × List Identity.Artifact × List Identity.Artifact) := [
  ("same_bundle_in_each_job", some Identity.prepared.id, [Identity.prepared], [Identity.prepared]),
  ("old_bundle_survives_later_attempt", some Identity.prepared.id,
    [Identity.prepared], [Identity.unrelated, Identity.prepared]),
  ("same_name_recreated_after_inspection", some Identity.prepared.id,
    [Identity.prepared], [Identity.replacement]),
  ("removed_after_inspection", some Identity.prepared.id, [Identity.prepared], []),
  ("receipt_missing_with_other_bundle_present", none, [Identity.unrelated], [Identity.replacement])
]

private def identityCorpus : String := String.join (identityCases.map fun (id, receipt, before, after) =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "artifact-receipt"), ("id", .str id),
    ("name", .str Identity.archiveName), ("receipt", toJson receipt),
    ("before", .arr (before.map artifactJson).toArray), ("after", .arr (after.map artifactJson).toArray),
    ("inspection", selectionJson (Identity.download receipt before)),
    ("publication", selectionJson (Identity.download receipt after)),
    ("by_name_after", selectionJson (Identity.downloadByName Identity.archiveName after))
  ]).compress ++ "\n")

private structure ArchiveFixture where
  id : String
  receipt : Option ArchiveReceipt.Bytes := some .prepared
  downloaded : List ArchiveReceipt.Entry := [.file .prepared]

private def archiveFixtures : List ArchiveFixture := [
  { id := "matches_producer" },
  { id := "different_archive", downloaded := [.file .different] },
  { id := "producer_digest_missing", receipt := none },
  { id := "no_raw_archive", downloaded := [] },
  { id := "multiple_raw_archives", downloaded := [.file .prepared, .file .different] },
  { id := "symlink_to_archive", downloaded := [.symlink] },
  { id := "digest_matches_invalid_zip", receipt := some .invalidZip, downloaded := [.file .invalidZip] }
]

private def bytesName : ArchiveReceipt.Bytes → String
  | .prepared => "prepared" | .different => "different" | .invalidZip => "invalid_zip"

private def rawEntryName : ArchiveReceipt.Entry → String
  | .file content => bytesName content
  | .symlink => "symlink"

private def archiveCorpus : String := String.join (archiveFixtures.map fun fixture =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "producer-digest"), ("id", .str fixture.id),
    ("receipt", toJson (fixture.receipt.map bytesName)),
    ("downloaded", toJson (fixture.downloaded.map rawEntryName)),
    ("expected", toJson ((ArchiveReceipt.admit fixture.receipt fixture.downloaded).map bytesName))
  ]).compress ++ "\n")

private def corpus : String := deliveryCorpus ++ identityCorpus ++ archiveCorpus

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
    let some fixture := fixtures.find? (fun fixture =>
      let download := receive fixture.digest fixture.layout
      inspectWithUploadLayoutCheck download fixture.visible !=
        inspectWithVerifiedBuilds download fixture.visible (evidence fixture)) | do
      IO.eprintln "missed PyPI upload variant: trusts_proof_filename"
      return 2
    IO.println s!"trusts_proof_filename: {fixture.id}"
    let some (label, _, _, _) := identityCases.find? (fun (_, receipt, _, after) =>
        Identity.download receipt after = .unavailable &&
          Identity.downloadByName Identity.archiveName after = .selected Identity.replacement.id) | do
      IO.eprintln "missed artifact selection variant: accepts_same_name_replacement"
      return 2
    IO.println s!"accepts_same_name_replacement: {label}"
    let some archive := archiveFixtures.find? (fun fixture =>
        fixture.downloaded = [.file .different] &&
          ArchiveReceipt.admit fixture.receipt fixture.downloaded = none) | do
      IO.eprintln "missed archive receipt variant: trusts_catalogue_alone"
      return 2
    IO.println s!"trusts_catalogue_alone: {archive.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_artifact_handoff --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.PyPIArtifactHandoffAuditMain

def main := ReleaseOracle.Cli.PyPIArtifactHandoffAuditMain.main
