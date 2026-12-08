import HoiminOracle.ReleaseManifestWriteModel
import HoiminOracle.ReleaseAdmissionModel
import Lean.Data.Json

open HoiminOracle HoiminOracle.ReleaseManifestWrite
open Lean (Json toJson)

private def manifestEntries : List ReleaseChecksum.Entry :=
  let names := ReleaseAdmission.supportingAssets "1.2.3" ++
    ReleaseAdmission.platforms.map (ReleaseAdmission.stableWheel "1.2.3")
  names.map fun name => ⟨name, String.ofList (List.replicate 64 'a')⟩

private def canonical := canonicalBytes manifestEntries
private def altered := (48 : UInt8) :: canonical.drop 1
private def previous := "previous release manifest\n".toUTF8.data.toList

private structure Fixture where
  id : String
  before : File := .bytes previous
  mode : Mode := .write .complete
  valid : Bool := true
  checkAfter : Bool := false
  retry : Bool := false

private def fixtures : List Fixture := [
  { id := "create_manifest_from_validated_assets", before := .absent, checkAfter := true },
  { id := "replace_prior_manifest_with_canonical_bytes", checkAfter := true },
  { id := "open_failure_preserves_prior_manifest", mode := .write .refused, checkAfter := true, retry := true },
  { id := "open_failure_before_creation_keeps_path_absent", mode := .write .refused, before := .absent, checkAfter := true },
  { id := "manifest_directory_blocks_open", before := .directory, checkAfter := true },
  { id := "transfer_failure_before_first_byte_truncates_prior_manifest", mode := .write (.interrupted 0),
    checkAfter := true, retry := true },
  { id := "interrupted_creation_leaves_prefix_inside_digest", before := .absent, mode := .write (.interrupted 17),
    checkAfter := true, retry := true },
  { id := "transfer_failure_keeps_an_already_written_manifest_prefix", mode := .write (.interrupted 128),
    checkAfter := true, retry := true },
  { id := "transfer_can_report_error_after_saving_all_bytes", mode := .write (.interrupted 10000),
    checkAfter := true },
  { id := "late_close_failure_keeps_verifiable_manifest", mode := .write .closeFailed, checkAfter := true },
  { id := "verify_canonical_bytes_without_rewriting", before := .bytes canonical, mode := .verify true },
  { id := "verify_rejects_different_bytes_at_canonical_size", before := .bytes altered, mode := .verify true },
  { id := "verify_requires_last_line_terminator", before := .bytes (canonical.take (canonical.length - 1)), mode := .verify true },
  { id := "verify_missing_path_without_attempting_read", before := .absent, mode := .verify false },
  { id := "verify_directory_without_attempting_read", before := .directory, mode := .verify false },
  { id := "verify_read_error_preserves_complete_manifest", before := .bytes canonical, mode := .verify false,
    checkAfter := true },
  { id := "upstream_error_skips_pending_manifest_write_fault", valid := false, mode := .write (.interrupted 0) },
  { id := "upstream_error_skips_pending_manifest_read_fault", valid := false, mode := .verify false }
]

private def pairs (valid : Bool) : List SbomAssembly.Pair :=
  (if valid then SbomAssembly.regular else { SbomAssembly.regular with checkedReport := .badJson }) ::
    List.replicate 5 SbomAssembly.regular

private def evaluate (fixture : Fixture) : Observation :=
  run (pairs fixture.valid) manifestEntries fixture.before fixture.mode

private def fileJson : File → Json
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .directory => Json.mkObj [("kind", .str "directory")]
  | .bytes data => if data = previous then Json.mkObj [("kind", .str "previous")]
    else if data = altered then Json.mkObj [("kind", .str "altered")]
    else Json.mkObj [("kind", .str "prefix"), ("count", toJson data.length)]

private def outcomeName : Outcome → String
  | .validationFailed _ => "validation_failed"
  | .written => "written" | .verified => "verified" | .mismatch => "mismatch"
  | .readFailed => "read_failed" | .openFailed => "open_failed"
  | .transferFailed => "transfer_failed" | .closeFailed => "close_failed"

private def accessName : Access → String
  | .none => "none" | .read => "read" | .write => "write"

private def observedJson (observed : Observation) : Json := Json.mkObj [
  ("result", .str (outcomeName observed.outcome)), ("access", .str (accessName observed.access)),
  ("file", fileJson observed.file)]

private def modeJson : Mode → Json
  | .verify readable => Json.mkObj [("operation", .str "verify"),
    ("fault", .str (if readable then "none" else "read"))]
  | .write event =>
    let (fault, extra) := match event with
      | .complete => ("none", []) | .refused => ("open", []) | .closeFailed => ("close", [])
      | .interrupted count => ("transfer", [("count", toJson count)])
    Json.mkObj ([("operation", .str "write"), ("fault", .str fault)] ++ extra)

private def fixtureJson (fixture : Fixture) : Json :=
  let observed := evaluate fixture
  let check := if fixture.checkAfter then [("verify_after",
    observedJson (run (pairs fixture.valid) manifestEntries observed.file (.verify true)))] else []
  let retry := if fixture.retry then [("retry",
    observedJson (run (pairs fixture.valid) manifestEntries observed.file (.write .complete)))] else []
  Json.mkObj ([("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("before", fileJson fixture.before), ("attempt", modeJson fixture.mode),
    ("valid", toJson fixture.valid), ("expected", observedJson observed)] ++ check ++ retry)

private def corpus := String.join (fixtures.map fun f => (fixtureJson f).compress ++ "\n")

private def variants : List (String × (Fixture → Observation)) := [
  ("roll_back_interrupted_manifest", fun fixture =>
    let observed := evaluate fixture
    if observed.outcome = .transferFailed then { observed with file := fixture.before } else observed),
  ("truncate_on_open_failure", fun fixture =>
    let observed := evaluate fixture
    if observed.outcome = .openFailed && fixture.before != .directory then { observed with file := .bytes [] } else observed),
  ("discard_manifest_after_close_error", fun fixture =>
    let observed := evaluate fixture
    if observed.outcome = .closeFailed then { observed with file := .absent } else observed),
  ("verify_checks_only_length", fun fixture =>
    let observed := evaluate fixture
    match observed.file, observed.outcome with
    | .bytes data, .mismatch =>
      if data.length = canonical.length then { observed with outcome := .verified } else observed
    | _, _ => observed),
  ("read_manifest_before_validation_finishes", fun fixture =>
    let observed := evaluate fixture
    match observed.outcome, fixture.mode with
    | .validationFailed _, .verify _ => { observed with access := .read }
    | _, _ => observed)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release manifest write corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, mutant) in variants do
      if let some fixture := fixtures.find? (fun f => mutant f != evaluate f) then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed release manifest write variant: {label}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_manifest_write --output PATH | --check PATH | --sensitivity"
    return 2
