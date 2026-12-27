import ReleaseOracle.PyPIArtifactHandoffModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIArtifactProducerAuditMain

open ReleaseOracle.PyPIArtifactHandoff
open Lean (Json toJson)

private structure Fixture where
  id : String
  selected : List Entry := entries .complete
  change : SourceChange := .stable
  visible : Bool := false

private def fixtures : List Fixture := [
  { id := "all_staged_files_are_archived" },
  { id := "missing_wheel_at_selection_is_not_detected", selected := entries .missingWheel },
  { id := "missing_build_attestation_at_selection_is_not_detected", selected := entries .missingAttestation },
  { id := "empty_selection_fails_before_sdk_upload", selected := [] },
  { id := "wheel_disappears_before_zip_specification", change := .missingBeforeSpecification (.wheel 2) },
  { id := "wheel_disappears_during_zip_creation", change := .missingDuringZip (.wheel 2) },
  { id := "wheel_disappears_during_zip_creation_with_existing_release", change := .missingDuringZip (.wheel 2), visible := true },
  { id := "attestation_disappears_during_zip_creation", change := .missingDuringZip (.attestation 2) },
  { id := "sole_selected_file_disappears_during_zip_creation", selected := [.wheel 0], change := .missingDuringZip (.wheel 0) }
]

private def entryName : Entry → String
  | .wheel n => s!"wheel:{n}" | .attestation n => s!"attestation:{n}" | .unexpected => "unexpected"

private def changeJson : SourceChange → Json
  | .stable => Json.mkObj [("when", .str "stable")]
  | .missingBeforeSpecification file => Json.mkObj [("when", .str "before_specification"), ("file", .str (entryName file))]
  | .missingDuringZip file => Json.mkObj [("when", .str "after_specification"), ("file", .str (entryName file))]

private def statusName : UploadStatus → String
  | .archived => "archived" | .noFiles => "no_files" | .sourceMissing => "source_missing"

private def callName : UploadCall → String
  | .create => "create" | .write => "write" | .finalize => "finalize"

private def inspectionName : Inspection → String
  | .blocked => "blocked" | .absent => "absent" | .verified => "verified" | .stagedWheelCount => "staged_wheel_count"
  | .invalidUploadLayout => "invalid_upload_layout"
  | .invalidBuildAttestation => "invalid_build_attestation"

private def outputJson (upload : Upload) (visible : Bool) : Json :=
  let inspection := inspectUploaded upload visible
  Json.mkObj [("status", .str (statusName upload.status)), ("archive", toJson (upload.archive.map (·.map entryName))),
    ("calls", toJson (upload.calls.map callName)), ("warned", toJson upload.warned),
    ("inspection", .str (inspectionName inspection)), ("upload_eligible", toJson (uploadEligible inspection))]

private def evaluate (fixture : Fixture) : Upload := produce fixture.selected fixture.change

private def corpus : String := String.join <| fixtures.map fun fixture =>
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("selected", toJson (fixture.selected.map entryName)), ("change", changeJson fixture.change),
    ("visible", toJson fixture.visible), ("expected", outputJson (evaluate fixture) fixture.visible)]).compress ++ "\n"

private def variants : List (String × (Fixture → Upload)) := [
  ("assumes_glob_requires_all_six_entries", fun fixture =>
    if fixture.selected = entries .complete then evaluate fixture else { status := .noFiles }),
  ("treats_zip_enoent_as_fatal", fun fixture =>
    let upload := evaluate fixture
    if upload.warned then { upload with status := .sourceMissing, archive := none, calls := [.create] } else upload),
  ("ignores_file_loss_before_specification", fun fixture =>
    match fixture.change with
    | .missingBeforeSpecification file => produce fixture.selected (.missingDuringZip file)
    | _ => evaluate fixture)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI artifact producer corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, broken) in variants do
      let some fixture := fixtures.find? (fun fixture => broken fixture != evaluate fixture) | do
        IO.eprintln s!"missed PyPI artifact producer variant: {label}"
        return 2
      IO.println s!"{label}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_artifact_producer --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.PyPIArtifactProducerAuditMain

def main := ReleaseOracle.Cli.PyPIArtifactProducerAuditMain.main
