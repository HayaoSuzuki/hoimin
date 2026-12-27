import ReleaseOracle.ReleasePackageModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleasePackageAuditMain

open ReleaseOracle.ReleasePackage

private structure Fixture where
  id : String
  attempt : Attempt
  retry : Bool := false

private def linux : Attempt := { (defaultAttempt .linux) with output := .previous }
private def windows : Attempt := { linux with platform := .windows }

private def withSharedSource (attempt : Attempt) (first : Member) (others : List Member) : Attempt :=
  { attempt with
    inputs := fun member => if others.contains member then attempt.inputs first else attempt.inputs member
    layout := fun member => if others.contains member then attempt.layout first else attempt.layout member }

private def withReadEnding (attempt : Attempt) (member : Member) (fault : ReadEvent) : Attempt :=
  { attempt with
    readEvents := fun key => if key = member then some fault else attempt.readEvents key }

private def withReadFault (attempt : Attempt) (member : Member) (written additionalUnread : Nat) : Attempt :=
  withReadEnding attempt member (.duringRead written additionalUnread)

private def fixtures : List Fixture := [
  ⟨"windows_normal_inventory", windows, false⟩,
  ⟨"linux_normal_inventory", linux, false⟩,
  ⟨"macos_normal_inventory", { linux with platform := .macos }, false⟩,
  ⟨"missing_readme_leaves_a_new_archive", withSource { windows with output := .absent } .readme .missing, false⟩,
  ⟨"zip_missing_license_leaves_sealed_prefix", withSource windows .license .missing, true⟩,
  ⟨"tar_missing_license_leaves_unsealed_prefix", withSource linux .license .missing, true⟩,
  ⟨"tar_missing_last_member_keeps_four_members", withSource linux .zstdLicense .missing, false⟩,
  ⟨"zip_missing_first_member_leaves_empty_archive", withSource windows .executable .missing, false⟩,
  ⟨"tar_missing_first_member_leaves_no_members", withSource linux .executable .missing, false⟩,
  ⟨"zip_adds_directory_entry", withSource windows .license .directory, false⟩,
  ⟨"tar_rejects_directory_when_opening_input", withSource linux .license .directory, false⟩,
  ⟨"zip_binary_directory_after_size_probe", withSource windows .executable .directory, false⟩,
  ⟨"tar_binary_directory_after_size_probe", withSource linux .executable .directory, false⟩,
  ⟨"zip_uses_contents_of_link_target", withSource windows .license .linkToFile, false⟩,
  ⟨"zip_link_to_empty_file_is_empty", withSource (withSource windows .readme .empty) .license .linkToEmpty, false⟩,
  ⟨"tar_stores_the_link_entry", withSource linux .license .linkToFile, false⟩,
  ⟨"tar_binary_link_after_size_probe", withSource linux .executable .linkToFile, false⟩,
  ⟨"empty_license_is_written", withSource linux .license .empty, false⟩,
  ⟨"binary_can_become_empty_after_probe", withSource linux .executable .empty, false⟩,
  ⟨"zip_close_error_after_complete_archive", { windows with closeOK := false }, false⟩,
  ⟨"tar_close_error_after_complete_archive", { linux with closeOK := false }, false⟩,
  ⟨"zip_close_error_masks_missing_source", { (withSource windows .license .missing) with closeOK := false }, false⟩,
  ⟨"tar_body_error_skips_regular_close", { (withSource linux .license .missing) with closeOK := false }, false⟩,
  ⟨"tar_gzip_exit_error_masks_missing_source", { (withSource linux .license .missing) with gzipCloseOK := false }, false⟩,
  ⟨"tar_gzip_close_error_after_complete_archive", { linux with gzipCloseOK := false }, false⟩,
  ⟨"invalid_version_precedes_platform_and_binary_checks", { linux with versionOK := false, platform := .other, binary := .missing }, false⟩,
  ⟨"unknown_platform_precedes_binary_check", { linux with platform := .other, binary := .missing }, false⟩,
  ⟨"missing_binary_preserves_previous_output", { linux with binary := .missing }, false⟩,
  ⟨"empty_binary_preserves_previous_output", { windows with binary := .empty }, false⟩,
  ⟨"mkdir_failure_creates_no_archive", { linux with mkdirOK := false, output := .absent }, false⟩,
  ⟨"output_path_is_a_directory", { windows with output := .directory }, false⟩,
  ⟨"tar_hardlinks_point_to_the_first_data_member", withSharedSource linux .readme [.license, .ruffLicense], false⟩,
  ⟨"tar_anchor_follows_archive_order_even_when_identity_label_is_last", withSharedSource
    linux .ruffLicense [.readme, .license], false⟩,
  ⟨"tar_stores_hardlink_to_empty_file", withSharedSource (withSource linux .readme .empty) .readme [.license], false⟩,
  ⟨"tar_preserves_executable_and_link_header_modes", withSharedSource linux .executable [.readme], false⟩,
  ⟨"zip_keeps_hardlinked_inputs_as_regular_members", withSharedSource windows .readme [.license], false⟩,
  ⟨"zip_keeps_hardlinked_empty_inputs_as_empty_members", withSharedSource
    (withSource windows .readme .empty) .readme [.license], false⟩,
  ⟨"zip_follows_nested_symbolic_link_to_shared_data", withSharedSource
    (withSource windows .ruffLicense .linkToFile) .readme [.license], false⟩,
  ⟨"tar_uses_regular_target_even_after_a_symbolic_link", withSharedSource
    (withSource linux .readme .linkToFile) .license [.ruffLicense], false⟩,
  ⟨"tar_keeps_hardlink_in_failed_prefix_and_retry", withSource
    (withSharedSource linux .readme [.license]) .zstdLicense .missing, true⟩,
  ⟨"zip_commits_copied_prefix_when_read_fails", withReadFault windows .license 32768 15231, true⟩,
  ⟨"tar_keeps_original_header_and_partial_payload", withReadFault linux .license 32768 15231, true⟩,
  ⟨"zip_first_read_failure_commits_zero_byte_member", withReadFault windows .executable 0 10, false⟩,
  ⟨"tar_first_read_failure_leaves_header_only", withReadFault linux .executable 0 10, false⟩,
  ⟨"zip_final_member_read_failure_still_fails_package", withReadFault windows .zstdLicense 32768 15231, false⟩,
  ⟨"zip_close_error_masks_member_read_error", withReadFault { windows with closeOK := false } .license 32768 15231, false⟩,
  ⟨"tar_copy_error_skips_tar_close", withReadFault { linux with closeOK := false } .license 32768 15231, false⟩,
  ⟨"gzip_exit_error_masks_tar_read_error", withReadFault { linux with gzipCloseOK := false } .license 32768 15231, false⟩,
  ⟨"tar_link_to_earlier_data_avoids_payload_read", withReadFault (withSharedSource linux .readme [.license])
    .license 0 10, false⟩,
  ⟨"zip_hardlinked_input_still_reads_payload", withReadFault (withSharedSource windows .readme [.license])
    .license 0 10, false⟩,
  ⟨"zip_early_eof_keeps_short_chunk_and_finishes_archive", withReadEnding windows .license
    (.prematureEOF 32771 15228), false⟩,
  ⟨"tar_early_eof_discards_short_chunk_and_keeps_declared_size", withReadEnding linux .license
    (.prematureEOF 32771 15228), true⟩,
  ⟨"zip_early_eof_before_first_byte_finishes_with_empty_entry", withReadEnding windows .license
    (.prematureEOF 0 10), false⟩,
  ⟨"tar_early_eof_in_final_read_discards_partial_payload", withReadEnding linux .license
    (.prematureEOF 8 2), false⟩,
  ⟨"zip_eof_probe_error_retains_all_current_bytes", withReadEnding windows .license
    (.eofProbeError 32771), true⟩,
  ⟨"tar_does_not_probe_eof_after_declared_size", withReadEnding linux .license
    (.eofProbeError 32771), false⟩,
  ⟨"zip_probes_eof_even_for_empty_file", withReadEnding (withSource windows .license .empty)
    .license (.eofProbeError 0), false⟩,
  ⟨"tar_does_not_read_a_declared_empty_file", withReadEnding (withSource linux .license .empty)
    .license (.eofProbeError 0), false⟩,
  ⟨"gzip_exit_error_masks_premature_eof", withReadEnding { linux with gzipCloseOK := false }
    .license (.prematureEOF 32771 15228), false⟩,
  ⟨"zip_short_entry_survives_later_member_failure", withSource
    (withReadEnding windows .license (.prematureEOF 32771 15228)) .zstdLicense .missing, false⟩,
  ⟨"zip_reads_appended_bytes_beyond_sampled_size", withReadEnding windows .license
    (.grows 48000 17538), false⟩,
  ⟨"tar_copies_only_sampled_size_of_growing_file", withReadEnding linux .license
    (.grows 48000 17538), false⟩,
  ⟨"zip_reads_growth_from_sampled_empty_file", withReadEnding (withSource windows .license .empty)
    .license (.grows 0 10), false⟩,
  ⟨"tar_keeps_sampled_empty_file_empty_after_growth", withReadEnding (withSource linux .license .empty)
    .license (.grows 0 10), false⟩,
  ⟨"grown_tar_anchor_still_has_a_hard_link", withReadEnding (withSharedSource linux .readme [.license])
    .readme (.grows 32768 2), false⟩,
  ⟨"tar_links_to_the_sampled_empty_anchor_after_growth", withReadEnding
    (withSharedSource (withSource linux .readme .empty) .readme [.license]) .readme (.grows 0 10), false⟩,
  ⟨"zip_hard_link_paths_sample_growth_at_each_open", withReadEnding (withSharedSource windows .readme [.license])
    .readme (.grows 32768 2), false⟩,
  ⟨"tar_later_hard_link_points_to_pre_growth_bytes", withReadEnding (withSharedSource linux .readme [.license])
    .license (.grows 32768 2), false⟩,
  ⟨"zip_later_hard_link_reads_appended_bytes", withReadEnding (withSharedSource windows .readme [.license])
    .license (.grows 32768 2), false⟩,
  ⟨"tar_growing_executable_keeps_sampled_size_and_header_mode", withReadEnding linux .executable
    (.grows 32768 2), false⟩,
  ⟨"zip_close_failure_retains_grown_entry_and_retry_replaces_it", withReadEnding { windows with closeOK := false }
    .license (.grows 32768 2), true⟩
]

private def platformName : Platform → String
  | .windows => "windows-x86_64" | .macos => "macos-aarch64"
  | .linux => "linux-x86_64" | .other => "unsupported"

private def formatName : Format → String | .zip => "zip" | .tarGz => "tar.gz"

private def memberName : Member → String
  | .executable => "hoimin"
  | .readme => "README.md"
  | .license => "LICENSE"
  | .ruffLicense => "vendor/ruff_python_parser/LICENSE"
  | .zstdLicense => "licenses/zstandard.txt"

private def inputName : Source → String
  | .file => "file" | .empty => "empty" | .directory => "directory"
  | .linkToFile | .linkToEmpty => "link" | .missing => "missing"

private def probeName : BinaryProbe → String
  | .present => "present" | .empty => "empty" | .missing => "missing"

private def issueName : Issue → String
  | .invalidVersion => "invalid_version" | .unknownPlatform => "unknown_platform"
  | .missingExecutable => "missing_executable" | .emptyExecutable => "empty_executable"
  | .mkdirFailed => "mkdir_failed" | .openFailed => "open_failed"
  | .missingMember member => "missing_member:" ++ memberName member
  | .directoryMember member => "directory_member:" ++ memberName member
  | .readFailed member .ioError => "read_failed:" ++ memberName member
  | .readFailed member .prematureEOF => "unexpected_eof:" ++ memberName member
  | .closeFailed => "close_failed"
  | .gzipCloseFailed => "gzip_close_failed"
  | .candidateMismatch => "candidate_mismatch"

private def outcomeName : Outcome → String
  | .packaged => "packaged" | .failed issue => issueName issue

private def archiveName (format : Format) (member : Member) : String :=
  if format = .zip ∧ member = .executable then "hoimin.exe" else memberName member

private def entryJson (format : Format) (entry : Entry) : Lean.Json :=
  let name := archiveName format entry.member
  let (actualName, kind) := match entry.kind with
    | .file => (name, "file") | .emptyFile => (name, "empty") | .shortFile _ => (name, "short_file")
    | .grownFile _ => (name, "grown_file")
    | .directory => (name ++ "/", "directory") | .link => (name, "link")
    | .hardLink _ => (name, "hardlink")
  let details := match entry.kind with
    | .hardLink anchor => [("target", Lean.Json.str (memberName anchor))]
    | .shortFile written | .grownFile written => [("written", Lean.toJson written)]
    | _ => []
  Lean.Json.mkObj ([("name", .str actualName), ("kind", .str kind),
    ("forced_executable_mode", Lean.toJson entry.forcedExecutableMode)] ++ details)

private def outputJson : Output → Lean.Json
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .previous => Lean.Json.mkObj [("kind", .str "previous")]
  | .directory => Lean.Json.mkObj [("kind", .str "directory")]
  | .archive format entries sealed interrupted => Lean.Json.mkObj ([
    ("kind", .str "archive"), ("format", .str (formatName format)),
    ("entries", .arr (entries.map (entryJson format)).toArray), ("sealed", Lean.toJson sealed)] ++
    match interrupted with
    | none => []
    | some entry => [("interrupted", Lean.Json.mkObj [
      ("name", .str (archiveName format entry.member)), ("written", Lean.toJson entry.written),
      ("declared_size", Lean.toJson entry.declaredSize)])])

private def sharedPaths (layout : Layout) : List (String × Lean.Json) :=
  inventory.filterMap fun member =>
    let representative := (inventory.find? (fun candidate => layout candidate == layout member)).getD member
    if representative = member then none else some (memberName member, .str (memberName representative))

private def readFaultJson (written bytes : Nat) (ending : Option String) : Lean.Json :=
  Lean.Json.mkObj ([("written", Lean.toJson written), ("bytes", Lean.toJson bytes)] ++
    match ending with | none => [] | some name => [("ending", .str name)])

private def attemptJson (attempt : Attempt) : Lean.Json :=
  let links := sharedPaths attempt.layout
  let faults := inventory.filterMap fun member =>
    let fault := match attempt.readEvents member with
      | some (.duringRead written unread) => some (readFaultJson written (written + 1 + unread) none)
      | some (.prematureEOF written unread) => some (readFaultJson written (written + 1 + unread) (some "premature_eof"))
      | some (.eofProbeError size) => some (readFaultJson size size (some "eof_probe_error"))
      | _ => none
    fault.map fun json => (memberName member, json)
  let growth := inventory.filterMap fun member => match attempt.readEvents member with
    | some (.grows sampled extra) => some (memberName member, Lean.Json.mkObj [
      ("sampled", Lean.toJson sampled), ("extra", Lean.toJson (extra + 1))])
    | _ => none
  Lean.Json.mkObj ([("version_ok", Lean.toJson attempt.versionOK), ("platform", .str (platformName attempt.platform)),
    ("binary_probe", .str (probeName attempt.binary)), ("mkdir_ok", Lean.toJson attempt.mkdirOK),
    ("initial_output", outputJson attempt.output),
    ("inputs", Lean.Json.mkObj (inventory.map fun member => (memberName member, .str (inputName (attempt.inputs member))))),
    ("close_ok", Lean.toJson attempt.closeOK), ("gzip_close_ok", Lean.toJson attempt.gzipCloseOK)] ++
    (if links.isEmpty then [] else [("hardlinks", Lean.Json.mkObj links)]) ++
    (if faults.isEmpty then [] else [("read_faults", Lean.Json.mkObj faults)]) ++
    (if growth.isEmpty then [] else [("growing_inputs", Lean.Json.mkObj growth)]))

private def observationJson (observation : Observation) : Lean.Json := Lean.Json.mkObj [
  ("result", .str (outcomeName observation.outcome)), ("output", outputJson observation.output)]

private def fixtureJson (fixture : Fixture) : Lean.Json :=
  let observation := package fixture.attempt
  let retry := if fixture.retry then observationJson
    (package { (defaultAttempt fixture.attempt.platform) with
      output := observation.output, layout := fixture.attempt.layout }) else .null
  Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str fixture.id), ("attempt", attemptJson fixture.attempt),
    ("expected", observationJson observation), ("retry_expected", retry),
    ("installation", observationJson (stagedPackage fixture.attempt))]

private def fileOpenCases : List (String × ArchiveFileAccess) := [
  ("source_fifo", { sourceFIFO := true }),
  ("occupied_candidate", { occupiedDraft := true }),
  ("readback_fifo", { draftFIFO := true }),
  ("source_fifo_after_open", { sourceBecomesFIFO := true })
]

private def accessObservationJson (observed : ArchiveAccessResult) : Lean.Json :=
  let result := match observed.outcome with
    | .result outcome => outcomeName outcome
    | .sourceNotRegular => "source_nonregular"
    | .occupiedDraft => "occupied_candidate"
    | .draftNotRegular => "draft_nonregular"
    | .waitingForWriter => "waiting_for_writer"
  let published := match observed.published with
    | .archive .. => "archive"
    | .previous => "previous"
    | .absent => "absent"
    | .directory => "directory"
  Lean.Json.mkObj [("result", .str result), ("published", .str published),
    ("peer_changed", Lean.toJson observed.peerChanged)]

private def fileOpenRows : List Lean.Json :=
  [Platform.linux, .windows].flatMap fun platform =>
    fileOpenCases.map fun (event, files) =>
      let attempt := { defaultAttempt platform with output := .previous }
      let observed := guardedPackage attempt files
      let retry := guardedPackage { attempt with output := observed.published } {}
      Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("platform", .str (platformName platform)),
        ("id", .str s!"archive_open_{platformName platform}_{event}"), ("archive_open", .str event),
        ("first", accessObservationJson observed), ("retry", accessObservationJson retry)]

private def corpus : String :=
  String.join ((fixtures.map fixtureJson ++ fileOpenRows).map fun row => Lean.Json.compress row ++ "\n")

private def wrongGrowthBound (selected : Format) (attempt : Attempt) : Observation :=
  let actual := package attempt
  match actual.output with
  | .archive format entries sealed interrupted =>
    if format = selected then
      let changed := entries.map fun entry => match entry.kind, attempt.readEvents entry.member with
        | .grownFile _, some (.grows sampled extra) =>
          { entry with kind := .grownFile (if format = .tarGz then sampled + 1 + extra else sampled) }
        | _, _ => entry
      { actual with output := .archive format changed sealed interrupted }
    else actual
  | _ => actual

private def variants : List (String × (Attempt → Observation)) := [
  ("check_sources_before_opening_output", fun attempt =>
    let actual := package attempt
    match actual.outcome with
    | .failed (.missingMember _) | .failed (.directoryMember _) => { actual with output := attempt.output }
    | _ => actual),
  ("seal_tar_on_body_error", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries false interrupted => { actual with output := .archive .tarGz entries true interrupted }
    | _ => actual),
  ("ignore_close_error", fun attempt => package { attempt with closeOK := true }),
  ("ignore_gzip_close_error", fun attempt => package { attempt with gzipCloseOK := true }),
  ("ignore_shared_input_identity", fun attempt => package { attempt with layout := id }),
  ("tar_reads_beyond_sampled_size", wrongGrowthBound .tarGz),
  ("zip_copies_only_sampled_size", wrongGrowthBound .zip),
  ("ignore_member_read_fault", fun attempt => package { attempt with readEvents := fun _ => none }),
  ("skip_zip_eof_probe", fun attempt =>
    let faults member := match attempt.readEvents member with
      | some (.eofProbeError _) => none
      | other => other
    package { attempt with readEvents := faults }),
  ("reject_premature_zip_eof", fun attempt =>
    let faults member := match attempt.readEvents member with
      | some (.prematureEOF written unread) => some (.duringRead written unread)
      | other => other
    if attempt.platform = .windows then package { attempt with readEvents := faults }
    else package attempt),
  ("keep_incomplete_tar_read", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries sealed (some interrupted) =>
      match attempt.readEvents interrupted.member with
      | some (.prematureEOF available _) =>
        { actual with output := .archive .tarGz entries sealed (some { interrupted with written := available }) }
      | _ => actual
    | _ => actual),
  ("discard_interrupted_member", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive format entries sealed _ => { actual with output := .archive format entries sealed none }
    | _ => actual),
  ("assume_partial_tar_size_equals_bytes_written", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries sealed (some interrupted) =>
      { actual with output := .archive .tarGz entries sealed (some { interrupted with declaredSize := interrupted.written }) }
    | _ => actual),
  ("dereference_tar_input", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries sealed interrupted =>
      let dereferenced := entries.map fun entry => if entry.kind = .link then { entry with kind := .file } else entry
      { actual with output := .archive .tarGz dereferenced sealed interrupted }
    | _ => actual)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release package corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluate) in variants do
      if let some witness := fixtures.find? (fun f => evaluate f.attempt != package f.attempt) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release package variant: {name}"
        return 2
    let acceptsAnyClosedCandidate (attempt : Attempt) : Observation :=
      installCandidate attempt.output (package attempt) true true
    if let some witness := fixtures.find? (fun f =>
      acceptsAnyClosedCandidate f.attempt != stagedPackage f.attempt) then
      IO.println s!"accept_closed_candidate_without_fingerprints: {witness.id}"
    else
      IO.eprintln "missed release package variant: accept_closed_candidate_without_fingerprints"
      return 2
    let attempt := { defaultAttempt .linux with output := .previous }
    for (event, files) in fileOpenCases do
      let correct := guardedPackage attempt files
      let mutant := guardedPackage attempt files
        (nonblocking := false) (exclusiveDraft := false) (sameHandle := false)
      if correct == mutant then
        IO.eprintln s!"missed archive file open variant: {event}"
        return 2
      IO.println s!"unsafe_archive_open: {event}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_package --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleasePackageAuditMain

def main := ReleaseOracle.Cli.ReleasePackageAuditMain.main
