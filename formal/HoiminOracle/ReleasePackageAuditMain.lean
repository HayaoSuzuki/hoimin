import HoiminOracle.ReleasePackageModel
import Lean.Data.Json

open HoiminOracle.ReleasePackage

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
    (withSharedSource linux .readme [.license]) .zstdLicense .missing, true⟩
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
  | .closeFailed => "close_failed"
  | .gzipCloseFailed => "gzip_close_failed"

private def outcomeName : Outcome → String
  | .packaged => "packaged" | .failed issue => issueName issue

private def entryJson (format : Format) (entry : Entry) : Lean.Json :=
  let name := if format = .zip ∧ entry.member = .executable then "hoimin.exe" else memberName entry.member
  let (actualName, kind) := match entry.kind with
    | .file => (name, "file") | .emptyFile => (name, "empty")
    | .directory => (name ++ "/", "directory") | .link => (name, "link")
    | .hardLink _ => (name, "hardlink")
  let target := match entry.kind with
    | .hardLink anchor => [("target", Lean.Json.str (memberName anchor))]
    | _ => []
  Lean.Json.mkObj ([("name", .str actualName), ("kind", .str kind),
    ("forced_executable_mode", Lean.toJson entry.forcedExecutableMode)] ++ target)

private def outputJson : Output → Lean.Json
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .previous => Lean.Json.mkObj [("kind", .str "previous")]
  | .directory => Lean.Json.mkObj [("kind", .str "directory")]
  | .archive format entries sealed => Lean.Json.mkObj [
    ("kind", .str "archive"), ("format", .str (formatName format)),
    ("entries", .arr (entries.map (entryJson format)).toArray), ("sealed", Lean.toJson sealed)]

private def sharedPaths (layout : Layout) : List (String × Lean.Json) :=
  inventory.filterMap fun member =>
    let representative := (inventory.find? (fun candidate => layout candidate == layout member)).getD member
    if representative = member then none else some (memberName member, .str (memberName representative))

private def attemptJson (attempt : Attempt) : Lean.Json :=
  let links := sharedPaths attempt.layout
  Lean.Json.mkObj ([("version_ok", Lean.toJson attempt.versionOK), ("platform", .str (platformName attempt.platform)),
    ("binary_probe", .str (probeName attempt.binary)), ("mkdir_ok", Lean.toJson attempt.mkdirOK),
    ("initial_output", outputJson attempt.output),
    ("inputs", Lean.Json.mkObj (inventory.map fun member => (memberName member, .str (inputName (attempt.inputs member))))),
    ("close_ok", Lean.toJson attempt.closeOK), ("gzip_close_ok", Lean.toJson attempt.gzipCloseOK)] ++
    if links.isEmpty then [] else [("hardlinks", Lean.Json.mkObj links)])

private def observationJson (observation : Observation) : Lean.Json := Lean.Json.mkObj [
  ("result", .str (outcomeName observation.outcome)), ("output", outputJson observation.output)]

private def fixtureJson (fixture : Fixture) : Lean.Json :=
  let observation := package fixture.attempt
  let retry := if fixture.retry then observationJson
    (package { (defaultAttempt fixture.attempt.platform) with
      output := observation.output, layout := fixture.attempt.layout }) else .null
  Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str fixture.id), ("attempt", attemptJson fixture.attempt),
    ("expected", observationJson observation), ("retry_expected", retry)]

private def corpus : String := String.join (fixtures.map fun fixture => (fixtureJson fixture).compress ++ "\n")

private def variants : List (String × (Attempt → Observation)) := [
  ("check_sources_before_opening_output", fun attempt =>
    let actual := package attempt
    match actual.outcome with
    | .failed (.missingMember _) | .failed (.directoryMember _) => { actual with output := attempt.output }
    | _ => actual),
  ("seal_tar_on_body_error", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries false => { actual with output := .archive .tarGz entries true }
    | _ => actual),
  ("ignore_close_error", fun attempt => package { attempt with closeOK := true }),
  ("ignore_gzip_close_error", fun attempt => package { attempt with gzipCloseOK := true }),
  ("ignore_shared_input_identity", fun attempt => package { attempt with layout := id }),
  ("dereference_tar_input", fun attempt =>
    let actual := package attempt
    match actual.output with
    | .archive .tarGz entries sealed =>
      let dereferenced := entries.map fun entry => if entry.kind = .link then { entry with kind := .file } else entry
      { actual with output := .archive .tarGz dereferenced sealed }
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
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_package --output PATH | --check PATH | --sensitivity"
    return 2
