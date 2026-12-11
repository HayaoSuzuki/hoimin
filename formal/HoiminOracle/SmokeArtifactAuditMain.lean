import HoiminOracle.SmokeArtifactModel
import Lean.Data.Json

open HoiminOracle.SmokeArtifact
open Lean (Json toJson)

private structure Fixture where
  id : String
  kind : Kind
  source : Option Digest := some .original
  receipt : Receipt := .validated .original
  edits : List Edit := []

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

private def observe (fixture : Fixture) (preserve := true) : Option Trace :=
  evaluate fixture.kind fixture.receipt fixture.source fixture.edits preserve

private def fixtureJson (fixture : Fixture) : Json :=
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("kind", .str (kindName fixture.kind)), ("receipt", .str (receiptName fixture.receipt)),
    ("source", toJson (fixture.source.map digestName)), ("edits", editsJson fixture.edits),
    ("expected", (observe fixture).map observedJson |>.getD .null)]

private def corpus : String :=
  String.join (fixtures.map fun fixture => (fixtureJson fixture).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus; return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale smoke artifact corpus: {path}"
    return 1
  | ["--sensitivity"] =>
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
