import ReleaseOracle.SmokeArtifactModel
import ReleaseOracle.SmokeManifestModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SmokeArtifactAuditMain

open ReleaseOracle.SmokeArtifact
open ReleaseOracle.SmokeReportWire (ReportFileEntry ReportFilePlan)
open Lean (Json toJson)

private structure Fixture where
  id : String
  kind : Kind
  source : Option Digest := some .original
  receipt : Receipt := .validated .original
  edits : List Edit := []
  files : Option InputFiles := none

private def fixtures : List Fixture := [
  { id := "zip_executes_and_reports_the_approved_snapshot", kind := .archive },
  { id := "zip_replaced_after_extraction_keeps_original_evidence", kind := .archive,
    edits := [(.execute, some .replacement)] },
  { id := "tar_unlinked_before_reporting_keeps_original_evidence", kind := .linuxArchive,
    edits := [(.report, none)] },
  { id := "wrong_release_archive_stops_before_extraction", kind := .archive,
    source := some .replacement },
  { id := "plain_development_wheel_uses_observed_bytes", kind := .wheel,
    source := some .replacement, receipt := .standalone },
  { id := "both_wheel_installers_use_one_snapshot", kind := .wheel,
    edits := [(.pip, some .replacement)] },
  { id := "abi_and_install_use_one_snapshot", kind := .abiWheel,
    edits := [(.auditwheel, some .replacement), (.pip, none)] },
  { id := "manifest_with_unapproved_bytes_blocks_wheel_smoke", kind := .abiWheel,
    receipt := .invalidManifest },
  { id := "manifest_without_the_wheel_row_blocks_smoke", kind := .wheel,
    receipt := .missingAsset },
  { id := "wrong_release_wheel_stops_before_abi_check", kind := .abiWheel,
    source := some .replacement }
]

private def openedFixtures : List Fixture := [
  { id := "artifact_fifo_after_path_check", kind := .wheel,
    files := some { artifact := { opened := .fifo } } },
  { id := "manifest_fifo_blocks_release_wheel", kind := .wheel,
    files := some { manifest := { opened := .fifo } } },
  { id := "manifest_fifo_blocks_release_archive", kind := .archive,
    files := some { manifest := { opened := .fifo } } },
  { id := "standalone_does_not_open_manifest_fifo", kind := .wheel, receipt := .standalone,
    files := some { manifest := { opened := .fifo } } },
  { id := "archive_and_manifest_can_be_symlinks_to_regular_files", kind := .archive,
    files := some { artifact := { opened := .symlinkToRegular }, manifest := { opened := .symlinkToRegular } } },
  { id := "manifest_symlink_to_fifo_is_refused", kind := .archive,
    files := some { manifest := { opened := .symlinkToFifo } } },
  { id := "archive_directory_is_refused", kind := .archive,
    files := some { artifact := { opened := .directory } } },
  { id := "missing_manifest_is_refused", kind := .wheel,
    files := some { manifest := { opened := .missing } } },
  { id := "opened_wheel_is_used_after_path_replaced_with_fifo", kind := .wheel,
    files := some { artifact := { opened := .regular, replacement := some .fifo } } },
  { id := "opened_manifest_is_used_after_path_replaced_with_fifo", kind := .wheel,
    files := some { manifest := { opened := .regular, replacement := some .fifo } } },
  { id := "opened_manifest_has_unapproved_bytes_after_path_repaired", kind := .archive,
    files := some { manifest := { opened := .differentBytes, replacement := some .regular } } },
  { id := "artifact_replaced_at_open_still_needs_approved_digest", kind := .archive,
    files := some { artifact := { opened := .differentBytes, replacement := some .regular } } },
]

private def kindName : Kind → String
  | .archive => "archive" | .linuxArchive => "linux_archive" | .wheel => "wheel" | .abiWheel => "abi_wheel"

private def useName : Use → String
  | .extract => "extract" | .elf => "elf" | .metadata => "metadata" | .auditwheel => "auditwheel"
  | .uvx => "uvx" | .pip => "pip" | .execute => "execute" | .report => "report"

private def digestName : Digest → String
  | .original => "original" | .replacement => "replacement"

private def receiptName : Receipt → String
  | .standalone => "standalone" | .validated digest => digestName digest
  | .invalidManifest => "invalid_manifest" | .missingAsset => "missing_asset"

private def editsJson (edits : List Edit) : Json :=
  Json.mkObj (edits.map fun (use, digest) => (useName use, toJson (digest.map digestName)))

private def observedJson (trace : Trace) : Json :=
  .arr (trace.map (fun (use, digest) => .arr #[.str (useName use), toJson (digest.map digestName)])).toArray

private def observe (fixture : Fixture) (preserve := true) (reopen := false) : Option Trace :=
  evaluateOpened fixture.kind fixture.receipt fixture.source fixture.edits (fixture.files.getD {}) preserve reopen

private def entryName : ReportFileEntry → String
  | .regular => "regular" | .differentBytes => "different_bytes" | .symlinkToRegular => "symlink_to_regular"
  | .fifo => "fifo" | .symlinkToFifo => "symlink_to_fifo" | .directory => "directory" | .missing => "missing"

private def planJson (plan : ReportFilePlan) : Json :=
  Json.mkObj ([("opened", .str (entryName plan.opened))] ++
    (plan.replacement.toList.map fun entry => ("replacement", .str (entryName entry))))

private def fixtureJson (fixture : Fixture) : Json :=
  Json.mkObj ([
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("kind", .str (kindName fixture.kind)), ("receipt", .str (receiptName fixture.receipt)),
    ("source", toJson (fixture.source.map digestName)), ("edits", editsJson fixture.edits),
    ("expected", (observe fixture).map observedJson |>.getD .null)] ++
    (fixture.files.toList.map fun files =>
      ("files", Json.mkObj [("artifact", planJson files.artifact), ("manifest", planJson files.manifest)])))

private inductive StartupTransport | flag | environment

private def modes : List (AssertionMode × Nat) :=
  [(.enabled, 0), (.optimized, 1), (.optimizedWithoutDocstrings, 2)]

private def startupEntries : List (EntryPoint × String) :=
  [(.wheel, "wheel"), (.archive, "archive"), (.exerciseCli, "exercise_cli")]

private def startupFixture (entry : EntryPoint) (name : String) (mode : AssertionMode) (level : Nat)
    (transport : StartupTransport) : Json :=
  let transportName := match transport with | .flag => "flag" | .environment => "environment"
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str s!"startup_{name}_{transportName}_{level}"),
    ("startup", Json.mkObj [("entry", .str name), ("optimization", toJson level), ("transport", .str transportName)]),
    ("admitted", toJson (enterSmoke entry mode).isSome)]

private def startupFixtures : List Json :=
  startupEntries.flatMap fun (entry, name) =>
    modes.flatMap fun (mode, level) =>
      [startupFixture entry name mode level .flag, startupFixture entry name mode level .environment]

private def archiveCopyFixtures : List Json :=
  ([.archive, .linuxArchive] : List Kind).flatMap fun kind =>
    let samples : List (String × List Nat × ArchiveCopyFault) := [
      ("empty_member", [], .none),
      ("exact_chunk", [42, 17], .none),
      ("multiple_chunks_and_tail", [42, 17, 0, 255, 12], .none),
      ("read_error_before_copy", [42], .read 0),
      ("read_error_after_partial_copy", [42, 17, 0], .read 1),
      ("occupied_destination", [42], .occupied),
      ("rename_error_after_complete_copy", [42, 17, 0], .rename)
    ]
    samples.map fun (name, source, fault) =>
      let (failure, after) := match fault with
        | .none => ("none", 0) | .read count => ("read", count)
        | .occupied => ("occupied", 0) | .rename => ("rename", 0)
      let result := copyArchive 1 source fault
      Json.mkObj [
        ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
        ("id", .str s!"{kindName kind}_{name}"),
        ("archive_copy", Json.mkObj [("kind", .str (kindName kind)), ("source", toJson source),
          ("failure", .str failure), ("after_chunks", toJson after)]),
        ("read_sizes", toJson result.readSizes), ("published", toJson result.published)]

private structure ManifestFixture where
  name : String
  source : String
  extra : Nat := 4
  row : String := "0123  artifact.zip"

private def manifestFixtures : List ManifestFixture := [
  { name := "empty", source := "" },
  { name := "no_delimiter_at_eof", source := "0123  artifact.zip" },
  { name := "exact_lf", source := "ignored\n0123  artifact.zip\nafter" },
  { name := "exact_cr", source := "ignored\r0123  artifact.zip\rafter" },
  { name := "crlf_split_into_single_bytes", source := "ignored\r\n0123  artifact.zip\r\nafter", extra := 0 },
  { name := "crlf_before_eof", source := "\r\n\r\n0123  artifact.zip\r\n" },
  { name := "partial_match_at_eof", source := "0123  artifact.zi" },
  { name := "matching_prefix_with_suffix", source := "0123  artifact.zip.bak\n" },
  { name := "matching_suffix_with_prefix", source := "!0123  artifact.zip\r" },
  { name := "matching_row_across_real_delimiter", source := "0123  arti\nfact.zip" },
  { name := "rematches_after_bad_row", source := "0123  artifact.ziX\r0123  artifact.zip\n" },
  { name := "repeated_row", source := "0123  artifact.zip\n0123  artifact.zip" },
  { name := "nul_does_not_end_row", source := "0123  artifact.zip\x00\n" },
  { name := "vertical_tab_does_not_end_row", source := "0123  artifact.zip\x0b\n" },
  { name := "unicode_filename_split_inside_codepoint", source := "0123  検証.zip\r\n", extra := 0,
    row := "0123  検証.zip" },
  { name := "unicode_line_separator_is_not_a_delimiter", source := "0123  artifact.zip\u2028" },
  { name := "different_spacing", source := "0123 artifact.zip\n0123   artifact.zip" },
  { name := "matched_row_with_unrelated_suffix", source := "0123  artifact.zip\ntrailing digest input" },
]

private def manifestFixtureJson (fixture : ManifestFixture) : Json :=
  let raw := fixture.source.toUTF8.data.toList
  let row := fixture.row.toUTF8.data.toList
  let listed := ReleaseOracle.SmokeManifest.containsRow (archiveChunks fixture.extra raw) row
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str s!"manifest_{fixture.name}"),
    ("manifest_scan", Json.mkObj [("wire", toJson (raw.map UInt8.toNat)),
      ("row", toJson (row.map UInt8.toNat)), ("chunk_bytes", toJson (fixture.extra + 1))]),
    ("listed", toJson listed)]

private def corpus : String :=
  let rows := (fixtures ++ openedFixtures).map fixtureJson ++ startupFixtures ++ archiveCopyFixtures ++
    manifestFixtures.map manifestFixtureJson
  String.join (rows.map fun row => row.compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus; return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale smoke artifact corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let executable := [42, 17, 0, 255, 12]
    let unboundedReads := [executable.length, 0]
    let complete := copyArchive 1 executable .none
    unless complete.readSizes.all (· ≤ 2) && unboundedReads.any (· > 2) do
      IO.eprintln "full archive read did not break the chunk bound"
      return 2
    IO.println "unbounded_archive_read: multiple_chunks_and_tail"
    let row := "0123  artifact.zip".toUTF8.data.toList
    let splitRow := archiveChunks 0 row
    let rowWithSuffix := archiveChunks (row.length - 1) (row ++ [33])
    unless ReleaseOracle.SmokeManifest.containsRow splitRow row &&
        !(splitRow.any fun chunk => ReleaseOracle.SmokeManifest.containsRow [chunk] row) do
      IO.eprintln "independent chunk scans did not miss the split manifest row"
      return 2
    unless !(ReleaseOracle.SmokeManifest.containsRow rowWithSuffix row) &&
        (rowWithSuffix.any fun chunk => ReleaseOracle.SmokeManifest.containsRow [chunk] row) do
      IO.eprintln "independent chunk scans did not accept a manifest row prefix"
      return 2
    IO.println "chunk_boundaries_are_not_record_boundaries: split_row_and_matching_prefix"
    for (entry, name) in startupEntries do
      for (mode, level) in modes.filter (fun pair => pair.1 != .enabled) do
        unless (enterSmoke entry mode).isNone && (enterSmoke entry mode false).isSome do
          IO.eprintln s!"disabled assertions were not detected: {name} at level {level}"
          return 2
        IO.println s!"unchecked_python_optimization: {name} at level {level}"
    for label in ["artifact_fifo_after_path_check", "manifest_fifo_blocks_release_wheel"] do
      let some fixture := openedFixtures.find? (·.id == label) | return 2
      unless (observe fixture).isNone && blockingWaitsForWriter (fixture.files.getD {}) fixture.receipt fixture.source do
        IO.eprintln s!"blocking artifact input did not wait: {label}"
        return 2
      IO.println s!"blocking_artifact_input: {label}"
    for fixture in openedFixtures.filter (fun fixture =>
        fixture.files.any (fun files => files.artifact.replacement.isSome || files.manifest.replacement.isSome)) do
      if observe fixture == observe fixture true true then
        IO.eprintln s!"reopening the artifact input did not affect acceptance: {fixture.id}"
        return 2
      IO.println s!"reopened_artifact_input: {fixture.id}"
    for (label, relevant) in [
        ("rehashes_archive_path_for_the_report", fun f : Fixture => f.kind == .archive),
        ("reopens_wheel_path_for_each_installer", fun f : Fixture => f.kind == .wheel),
        ("reopens_wheel_after_abi_inspection", fun f : Fixture => f.kind == .abiWheel)] do
      let some fixture := fixtures.find? (fun f => relevant f && observe f false != observe f) | do
        IO.eprintln s!"missed smoke artifact variant: {label}"
        return 2
      IO.println s!"{label}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_smoke_artifact --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SmokeArtifactAuditMain

def main := ReleaseOracle.Cli.SmokeArtifactAuditMain.main
