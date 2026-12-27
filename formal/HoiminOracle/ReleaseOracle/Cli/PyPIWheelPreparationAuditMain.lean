import ReleaseOracle.PyPIWheelPreparationModel
import ReleaseOracle.ReleaseAdmissionModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIWheelPreparationAuditMain

open ReleaseOracle ReleaseOracle.PyPIWheelPreparation
open ReleaseOracle.ReleaseWheelStage (File Files Wheel CopyIssue)
open Lean (Json toJson)

inductive Existing | absent | directory | file
  deriving DecidableEq

inductive Retry | none | same | fresh

private def name (wheel : Wheel) : String :=
  ReleaseAdmission.stableWheel "1.2.3" (match wheel with
    | .alpha => .macos | .beta => .linux | .gamma | .spare => .windows)

private def completeSize : Nat := 64
private def complete : File := .bytes (List.replicate completeSize 7)
private def changedBytes : List UInt8 := List.replicate (completeSize - 1) 7 ++ [9]

private structure Fixture where
  id : String
  prior : Existing := .absent
  validation : WheelValidation.BatchOutcome := .readyToStage
  claimOK : Bool := true
  missing : Option Wheel := none
  changed : Option Wheel := none
  failed : Option (Wheel × Nat) := none
  retry : Retry := .none

private def partialCopy : Fixture := {
  id := "second_transfer_failure_removes_claimed_output"
  failed := some (.beta, 17)
}

private def fixtures : List Fixture := [
  { id := "private_wheels_copied_in_sorted_filename_order" },
  { id := "existing_directory_is_preserved", prior := .directory },
  { id := "existing_file_at_output_is_preserved", prior := .file },
  { id := "last_digest_failure_precedes_occupied_destination", prior := .directory, validation := .badDigest 2 },
  { id := "last_metadata_failure_leaves_destination_absent", validation := .badWheel 2 (.badHeader "License-Expression") },
  { id := "destination_creation_refused_after_validation", claimOK := false },
  { id := "source_disappears_before_first_copy_open", missing := some .alpha, retry := .same },
  { id := "source_disappears_after_first_successful_copy", missing := some .beta },
  { id := "failure_after_open_removes_empty_first_wheel", failed := some (.alpha, 0) },
  partialCopy,
  { partialCopy with id := "same_destination_retry_recopies_after_failed_transfer", retry := .same },
  { partialCopy with id := "fresh_destination_retry_recopies_all_wheels", retry := .fresh },
  { id := "last_transfer_error_discards_even_complete_bytes", failed := some (.gamma, 1000000), retry := .same },
  { id := "same_destination_retry_refuses_successful_directory", retry := .same },
  { id := "same_size_source_update_is_rejected_before_preparation_succeeds",
    changed := some .gamma, retry := .fresh }
]

private def sources (missing changed : Option Wheel) : Files :=
  fun wheel => if missing = some wheel then .absent
    else if changed = some wheel then .bytes changedBytes else complete

private def initial : Existing → Output
  | .absent => .absent
  | .directory | .file => .foreign

private def failAfter (fixture : Fixture) (wheel : Wheel) : Option Nat :=
  fixture.failed.filter (·.1 == wheel) |>.map Prod.snd

private def evaluate (fixture : Fixture) : Observation :=
  prepare fixture.validation (initial fixture.prior) fixture.claimOK
    (sources fixture.missing fixture.changed) (failAfter fixture)

private def validationName : WheelValidation.BatchOutcome → String
  | .readyToStage => "valid" | .badDigest _ => "digest_failed" | .badWheel .. => "wheel_failed"

private def issueName : CopyIssue → String
  | .sourceMissing => "source_missing" | .sourceDirectory => "source_directory"
  | .destinationDirectory => "destination_directory" | .interrupted => "transfer_failed"
  | .contentChanged => "content_changed"

private def resultName : Result → String
  | .prepared => "prepared" | .outputExists => "output_exists" | .createFailed => "create_failed"
  | .validationFailed reason => validationName reason
  | .copyFailed wheel issue => issueName issue ++ ":" ++ name wheel
  | .copyDigestFailed => "copy_digest_failed"

private def fileJson : File → Json
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .directory => Json.mkObj [("kind", .str "directory")]
  | .bytes data => if data == changedBytes then Json.mkObj [("kind", .str "complete_changed")]
    else if data.length = completeSize then Json.mkObj [("kind", .str "complete")]
    else Json.mkObj [("kind", .str "prefix"), ("count", toJson data.length)]

private def outputJson : Output → Json
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .foreign => Json.mkObj [("kind", .str "foreign")]
  | .owned files => Json.mkObj [("kind", .str "owned"),
    ("files", Json.mkObj (inventory.map fun wheel => (name wheel, fileJson (files wheel))))]

private def observedJson (observed : Observation) : Json := Json.mkObj [
  ("result", .str (resultName observed.result)), ("output", outputJson observed.output),
  ("claim_attempted", toJson observed.claimAttempted), ("copies", toJson (observed.copies.map name))]

private def retryJson (fixture : Fixture) (observed : Observation) : List (String × Json) :=
  let validation := match fixture.changed with
    | some wheel => WheelValidation.BatchOutcome.badDigest (inventory.idxOf wheel)
    | none => .readyToStage
  let result before := observedJson (prepare validation before true (sources none fixture.changed) (fun _ => none))
  match fixture.retry with
  | .none => []
  | .same => [("retry", Json.mkObj [("destination", .str "same"), ("expected", result observed.output)])]
  | .fresh => [("retry", Json.mkObj [("destination", .str "fresh"), ("expected", result .absent)])]

private def fixtureJson (fixture : Fixture) : Json :=
  let observed := discardFailedTransfer (sources none none) (evaluate fixture)
  let prior := match fixture.prior with | .absent => "absent" | .directory => "directory" | .file => "file"
  let transfer := match fixture.failed with
    | none => []
    | some (wheel, count) => [("transfer", Json.mkObj [("name", .str (name wheel)), ("count", toJson count)])]
  let change := match fixture.changed with
    | none => []
    | some wheel => [("changed", .str (name wheel))]
  Json.mkObj ([("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("prior", .str prior), ("validation", .str (validationName fixture.validation)), ("claim_ok", toJson fixture.claimOK),
    ("missing", toJson (fixture.missing.map name)), ("expected", observedJson observed),
    ("passes_copy_recheck", toJson (passesCopyRecheck (sources none none) observed))] ++
    transfer ++ change ++ retryJson fixture observed)

private def wheelOpenCases : List (String × WheelOpenFault) := [
  ("release_json", .fifo .releaseJson),
  ("manifest", .fifo .manifest),
  ("wheel_digest", .fifo .wheelDigest),
  ("project", .fifo .project),
  ("wheel_metadata", .fifo .wheelMetadata),
  ("license", .fifo .license),
  ("copy_source", .fifo .copySource),
  ("occupied_draft", .occupiedDraft),
  ("draft_digest", .fifo .draftDigest),
  ("draft_metadata", .fifo .draftMetadata),
  ("extra_draft", .extraDraft),
  ("linked_readback", .linkedReadback)
]

private def wheelOpenObservationJson (observed : WheelOpenObservation) : Json :=
  let result := match observed.outcome with
    | .nonRegular => "nonregular"
    | .foreignStage => "foreign_stage"
    | .outputExists => "output_exists"
    | .copyMismatch => "copy_mismatch"
    | .inventoryMismatch => "inventory_mismatch"
    | .prepared => "prepared"
    | .waitingForWriter => "waiting_for_writer"
  Json.mkObj [("result", .str result), ("published", toJson observed.published.isSome),
    ("stage_retained", toJson (observed.stage != .absent)), ("peer_changed", toJson observed.peerChanged)]

private def wheelOpenBundle : Bundle := inventory.map fun wheel => (name wheel, [1, 2])

private def wheelOpenFixtureJson (label : String) (fault : WheelOpenFault) : Json :=
  let first := prepareWithFileAccess (some fault) wheelOpenBundle wheelOpenBundle none .absent
  let blockedRetry := if first.stage = .foreign then
    some (prepareWithFileAccess none wheelOpenBundle wheelOpenBundle first.published first.stage)
    else none
  let recoveredStage := if first.stage = .foreign then .payload else first.stage
  let cleanRetry := prepareWithFileAccess none wheelOpenBundle wheelOpenBundle first.published recoveredStage
  let observed := [first] ++ blockedRetry.toList ++ [cleanRetry]
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str s!"pypi_wheel_open_{label}"),
    ("wheel_open", .str label), ("observed", .arr (observed.map wheelOpenObservationJson).toArray)]

private def corpus := String.join ((fixtures.map fixtureJson ++
  wheelOpenCases.map (fun (label, event) => wheelOpenFixtureJson label event)).map
  fun row => Json.compress row ++ "\n")

private def publicationCuts : List (String × PublicationCut) :=
  [("before-marker", .beforeMarker), ("during-copy", .duringCopy), ("before-publish", .beforePublish),
    ("after-publish", .afterPublish), ("during-discard", .duringDiscard)]

private def draftStageName : DraftStage → String
  | .absent => "absent"
  | .empty => "empty"
  | .markerOnly => "marker"
  | .payload => "payload"
  | .foreign => "foreign"

private def exitFixtures : List Json := publicationCuts.map fun (name, cut) =>
  let bundle : Bundle := [("first.whl", [0]), ("second.whl", [1]), ("third.whl", [2])]
  let copied := if cut = PublicationCut.duringCopy then bundle.take 1 else bundle
  let visible := afterProcessExit cut bundle copied none
  let draft := stageAtExit cut
  let reclaimed := (acquireStage ⟨false, draft, visible⟩).bind reclaimStage
  let retry := publishDirectory bundle bundle visible
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str name), ("cut", .str name),
    ("published_after_exit", toJson visible.isSome), ("retry_allowed", toJson visible.isNone),
    ("stage_after_exit", .str (draftStageName draft)),
    ("stage_reclaimed", toJson (reclaimed.any (fun state => state.draft == DraftStage.absent))),
    ("published_after_retry", toJson retry.isSome)]

private def identityFixtures : List (String × DirectoryIdentity × Bool) := [
  ("directory_before_rename", .otherDirectory, true),
  ("link_before_rename", .directoryLink, true),
  ("directory_after_rename", .otherDirectory, false),
  ("link_after_rename", .directoryLink, false)]

private def observeIdentity (replacement : DirectoryIdentity) (beforeRename : Bool)
    (checkSource checkReceipt : Bool := true) : IdentityObservation :=
  publishWithIdentity none (if beforeRename then replacement else .approved)
    replacement checkSource checkReceipt

private def identityFixturesJson : List Json := identityFixtures.map fun (name, replacement, beforeRename) =>
  let observed := observeIdentity replacement beforeRename
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str name),
    ("timing", .str (if beforeRename then "before_rename" else "after_rename")),
    ("linked", toJson (replacement == DirectoryIdentity.directoryLink)), ("expected", Json.mkObj [
      ("accepted", toJson observed.accepted), ("occupied", toJson observed.output.isSome),
      ("stage_retained", toJson observed.retained),
      ("retry_needs_repair", toJson (needsExternalRepair observed))])]

private def boundaryFixturesJson : List Json :=
  let copied := createDraftChild .approved .directoryLink
  let confirmed := confirmPublishedBytes (publishWithIdentity none .approved .approved) false
  [Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str "replace_parent_at_child_create"),
      ("boundary", .str "copy_parent"), ("expected", Json.mkObj [
        ("peer_written", toJson (copied == some .directoryLink)),
        ("original_written", toJson (copied == some .approved))])],
    Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str "change_bytes_before_rename"),
      ("boundary", .str "publish_wheel"), ("expected", Json.mkObj [
        ("accepted", toJson confirmed.accepted), ("occupied", toJson confirmed.output.isSome)])],
    Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str "change_attestation_after_rename"),
      ("boundary", .str "publish_sidecar"), ("expected", Json.mkObj [
        ("accepted", toJson confirmed.accepted), ("occupied", toJson confirmed.output.isSome)])]] ++
  ["replace_marked_stage", "replace_draft_and_rewrite_receipt"].map fun id =>
    let target := claimedDraftTarget .otherDirectory .otherDirectory
    Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str id),
      ("boundary", .str "copy_receipt"), ("expected", Json.mkObj [
        ("replacement_written", toJson target.isSome),
        ("replacement_retained", toJson (target.isNone))])]

private def originalVersion : FileVersion := ⟨1, 0⟩

private def originalReadback : PublishedReadback :=
  ⟨originalVersion, originalVersion, originalVersion, originalVersion, true⟩

private def readbackFixtures : List (String × PublishedReadback) := [
  ("during_hash", { originalReadback with hashed := ⟨1, 1⟩, final := ⟨1, 1⟩ }),
  ("between_hashes", { originalReadback with final := ⟨1, 1⟩ }),
  ("replace_inode", { originalReadback with final := ⟨2, 0⟩ })]

private def observeVersions (row : PublishedReadback) (checkVersions : Bool := true) :
    IdentityObservation :=
  confirmReadback (publishWithIdentity none .approved .approved)
    [row, originalReadback, originalReadback] checkVersions

private def readbackFixturesJson : List Json := readbackFixtures.map fun (id, row) =>
  let observed := observeVersions row
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str id),
    ("boundary", .str "publication_version"), ("expected", Json.mkObj [
      ("accepted", toJson observed.accepted), ("occupied", toJson observed.output.isSome)])]

private def directoryReadbackCases : List (String × DirectoryIdentity) :=
  [("replaced_before_directory_open", .otherDirectory), ("replaced_before_inventory", .approved)]

private def directoryReadbackFixturesJson : List Json := directoryReadbackCases.map fun (id, opened) =>
  let accepted := confirmDirectoryReadback opened .otherDirectory false true
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str id),
    ("boundary", .str "publication_directory"), ("expected", Json.mkObj [
      ("accepted", toJson accepted), ("occupied", toJson true)])]

private def publicationCorpus := String.join
  ((exitFixtures ++ identityFixturesJson ++ boundaryFixturesJson ++ readbackFixturesJson ++
    directoryReadbackFixturesJson).map (·.compress ++ "\n"))

private def variants : List (String × (Fixture → Observation)) := [
  ("claim_before_all_wheels_validate", fun fixture =>
    prepare .readyToStage (initial fixture.prior) fixture.claimOK
      (sources fixture.missing fixture.changed) (failAfter fixture)),
  ("reuse_existing_output", fun fixture =>
    prepare fixture.validation .absent fixture.claimOK (sources fixture.missing fixture.changed) (failAfter fixture)),
  ("ignore_transfer_error_after_complete_copy", fun fixture =>
    prepare fixture.validation (initial fixture.prior) fixture.claimOK (sources fixture.missing fixture.changed)
      (fun wheel => (failAfter fixture wheel).filter (· < completeSize))),
  ("assume_copy_reads_validated_bytes", fun fixture =>
    prepare fixture.validation (initial fixture.prior) fixture.claimOK (sources fixture.missing none) (failAfter fixture))
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI wheel preparation corpus: {path}"
    return 1
  | ["--output-publication", path] =>
    IO.FS.writeFile path publicationCorpus
    return 0
  | ["--check-publication", path] =>
    if (← IO.FS.readFile path) == publicationCorpus then return 0
    IO.eprintln s!"stale PyPI directory publication corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (event, fault) in wheelOpenCases do
      let guarded := prepareWithFileAccess (some fault) wheelOpenBundle wheelOpenBundle none .absent
      let withoutGuards := prepareWithFileAccess (some fault) wheelOpenBundle wheelOpenBundle none .absent
        (nonblocking := false) (exclusive := false) (inspectDraft := false)
      if guarded == withoutGuards then
        IO.eprintln s!"missed unsafe PyPI wheel open variant: {event}"
        return 2
      IO.println s!"unsafe_pypi_wheel_open: {event}"
    for (label, mutant) in variants do
      if let some fixture := fixtures.find? (fun f => observedJson (mutant f) != observedJson (evaluate f)) then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed PyPI wheel preparation variant: {label}"
        return 2
    let failed := evaluate partialCopy
    if observedJson failed == observedJson (discardFailedTransfer (sources none none) failed) then
      IO.eprintln "missed PyPI wheel preparation variant: leave_failed_output"
      return 2
    IO.println s!"leave_failed_output: {partialCopy.id}"
    let some witness := fixtures.find? (fun fixture =>
        let observed := evaluate fixture
        passesCopyRecheck (sources none fixture.changed) observed !=
          passesCopyRecheck (sources none none) observed) | do
      IO.eprintln "missed PyPI wheel preparation variant: recheck_uses_current_source_digests"
      return 2
    IO.println s!"recheck_uses_current_source_digests: {witness.id}"
    let bundle : Bundle := [("wheel.whl", [0])]
    unless publishDirectory bundle bundle (some []) != (some bundle : Option Bundle) do
      IO.eprintln "missed PyPI directory publication variant: replace_empty_destination"
      return 2
    IO.println "replace_empty_destination: existing empty directory"
    for (name, checkSource, checkReceipt) in
        [("rename_replaced_draft", false, true), ("accept_without_readback", true, false)] do
      let some (id, _, _) := identityFixtures.find? (fun (_, replacement, beforeRename) =>
          observeIdentity replacement beforeRename checkSource checkReceipt !=
            observeIdentity replacement beforeRename) | do
        IO.eprintln s!"missed PyPI directory identity variant: {name}"
        return 2
      IO.println s!"{name}: {id}"
    if createDraftChild .approved .directoryLink == createDraftChild .approved .directoryLink false then
      IO.eprintln "missed PyPI directory mutation: reopen_parent_by_name"
      return 2
    IO.println "reopen_parent_by_name: replace_parent_at_child_create"
    unless claimedDraftTarget .otherDirectory .otherDirectory false == some .otherDirectory &&
        claimedDraftTarget .otherDirectory .otherDirectory == none do
      IO.eprintln "missed PyPI directory mutation: trust_replacement_receipt"
      return 2
    IO.println "trust_replacement_receipt: replace_draft_and_rewrite_receipt"
    let published := publishWithIdentity none .approved .approved
    if confirmPublishedBytes published false == confirmPublishedBytes published false false then
      IO.eprintln "missed PyPI directory mutation: accept_without_matching_bytes"
      return 2
    IO.println "accept_without_matching_bytes: change_bytes_before_rename"
    for (name, row) in readbackFixtures do
      if observeVersions row == observeVersions row false then
        IO.eprintln s!"missed PyPI readback version change: {name}"
        return 2
      IO.println s!"trust_digest_without_file_version: {name}"
    for (name, opened) in directoryReadbackCases do
      unless !confirmDirectoryReadback opened .otherDirectory false true &&
          confirmDirectoryReadback opened .otherDirectory false true false do
        IO.eprintln s!"missed PyPI directory readback substitution: {name}"
        return 2
      IO.println s!"readback_by_substituted_path: {name}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_wheel_preparation --output PATH | --check PATH | --output-publication PATH | --check-publication PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.PyPIWheelPreparationAuditMain

def main := ReleaseOracle.Cli.PyPIWheelPreparationAuditMain.main
