import ReleaseOracle.ReleaseManifestWriteModel
import ReleaseOracle.ReleaseAdmissionModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseManifestWriteAuditMain

open ReleaseOracle ReleaseOracle.ReleaseManifestWrite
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
  replaceOK : Bool := true

private def fixtures : List Fixture := [
  { id := "create_manifest_from_validated_assets", before := .absent, checkAfter := true },
  { id := "replace_prior_manifest_with_canonical_bytes", checkAfter := true },
  { id := "open_failure_preserves_prior_manifest", mode := .write .refused, checkAfter := true, retry := true },
  { id := "open_failure_before_creation_keeps_path_absent", mode := .write .refused, before := .absent, checkAfter := true },
  { id := "manifest_directory_blocks_publication", before := .directory, checkAfter := true },
  { id := "transfer_failure_before_first_byte", mode := .write (.interrupted 0),
    checkAfter := true, retry := true },
  { id := "interrupted_creation_inside_digest", before := .absent, mode := .write (.interrupted 17),
    checkAfter := true, retry := true },
  { id := "transfer_failure_after_writing_a_prefix", mode := .write (.interrupted 128),
    checkAfter := true, retry := true },
  { id := "transfer_can_report_error_after_saving_all_bytes", mode := .write (.interrupted 10000),
    checkAfter := true },
  { id := "late_close_failure_before_replacement", mode := .write .closeFailed, checkAfter := true },
  { id := "late_close_failure_preserves_canonical_manifest", before := .bytes canonical,
    mode := .write .closeFailed, checkAfter := true },
  { id := "short_return_with_incomplete_candidate", before := .bytes canonical,
    mode := .write (.shortReturn 128), checkAfter := true, retry := true },
  { id := "failed_rename_preserves_the_public_manifest", checkAfter := true, retry := true, replaceOK := false },
  { id := "failed_rename_before_creation_preserves_absence", before := .absent,
    checkAfter := true, retry := true, replaceOK := false },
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
  | .transferFailed => "transfer_failed" | .closeFailed => "close_failed" | .replaceFailed => "replace_failed"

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
      | .shortReturn count => ("short", [("count", toJson count)])
    Json.mkObj ([("operation", .str "write"), ("fault", .str fault)] ++ extra)

private def fixtureJson (fixture : Fixture) : Json :=
  let observed := evaluate fixture
  let atomic := runAtomic (pairs fixture.valid) manifestEntries fixture.before fixture.mode fixture.replaceOK
  let check := if fixture.checkAfter then [("verify_after",
    observedJson (run (pairs fixture.valid) manifestEntries observed.file (.verify true))),
    ("atomic_verify_after", observedJson (runAtomic (pairs fixture.valid) manifestEntries atomic.file (.verify true)))] else []
  let retry := if fixture.retry then [("retry",
    observedJson (run (pairs fixture.valid) manifestEntries observed.file (.write .complete))),
    ("atomic_retry", observedJson (runAtomic (pairs fixture.valid) manifestEntries atomic.file (.write .complete)))] else []
  Json.mkObj ([("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("before", fileJson fixture.before), ("attempt", modeJson fixture.mode),
    ("valid", toJson fixture.valid), ("replace_ok", toJson fixture.replaceOK),
    ("expected", observedJson observed), ("atomic_expected", observedJson atomic)] ++ check ++ retry)

private def handleJson : ChecksumHandle → Json
  | .regular data => Json.mkObj [("kind", .str "regular"), ("data", toJson (data.map UInt8.toNat))]
  | .linkedRegular data => Json.mkObj [("kind", .str "linked_regular"), ("data", toJson (data.map UInt8.toNat))]
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .directory => Json.mkObj [("kind", .str "directory")]
  | .fifo => Json.mkObj [("kind", .str "fifo")]

private def readbackName : ChecksumReadback → String
  | .equal => "equal" | .mismatch => "mismatch"
  | .openFailed => "open_failed" | .waitingForWriter => "waiting_for_writer"

private def probeCases : List (String × Bytes × ChecksumHandle) := [
  ("exact_manifest", [4, 3], .regular [4, 3]),
  ("short_manifest", [4, 3], .regular [4]),
  ("different_manifest_same_length", [4, 3], .regular [3, 4]),
  ("extra_byte_after_exact_prefix", [4, 3], .regular [4, 3, 2]),
  ("several_extra_bytes_after_exact_prefix", [4, 3], .regular [4, 3, 2, 1]),
  ("exact_empty_manifest", [], .regular []),
  ("nonempty_manifest_when_empty_expected", [], .regular [4]),
  ("link_to_exact_manifest", [4, 3], .linkedRegular [4, 3]),
  ("link_to_extended_manifest", [4, 3], .linkedRegular [4, 3, 2, 1]),
  ("missing_manifest", [4, 3], .absent),
  ("manifest_directory", [4, 3], .directory)
]

private def probeJson (name : String) (expected : Bytes) (file : ChecksumHandle) : Json :=
  let probe := checksumVerification expected file file
  Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "readback"), ("id", .str name),
    ("input", toJson (expected.map UInt8.toNat)), ("file", handleJson file),
    ("result", .str (readbackName probe.result)), ("requested", toJson probe.requested)]

private def corpus := String.join ((fixtures.map fixtureJson ++
  probeCases.map (fun (name, expected, file) => probeJson name expected file)).map
  fun row => Json.compress row ++ "\n")

private def recoveryCuts : List (String × RecoveryCut) :=
  [("after-marker", .afterMarker), ("before-replace", .beforeReplace), ("after-replace", .afterReplace)]

private def recoveryCases : List (File × (String × RecoveryCut)) :=
  [File.absent, .bytes previous].flatMap fun before => recoveryCuts.map (before, ·)

private def stageName : RecoveryStage → String
  | .absent => "absent" | .marked => "marked" | .draft => "draft" | .foreign => "foreign"

private def recoveryStateJson (state : RecoveryState) : Json :=
  Json.mkObj [("file", fileJson state.file), ("stage", .str (stageName state.stage))]

private def recoveryCorpus := String.join (recoveryCases.map fun (before, name, cut) =>
  let stopped := interruptedState canonical before cut
  let (verified, afterVerify) := verifyRecovery canonical stopped
  (Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str s!"{name}-{if before = .absent then "missing" else "existing"}"),
    ("cut", .str name), ("before", fileJson before), ("after_exit", recoveryStateJson stopped),
    ("verified", toJson (decide (verified = some .verified))), ("after_verify", recoveryStateJson afterVerify),
    ("after_retry", recoveryStateJson (retryRecovery canonical stopped))]).compress ++ "\n")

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
  | ["--output-recovery", path] =>
    IO.FS.writeFile path recoveryCorpus
    return 0
  | ["--check-recovery", path] =>
    if (← IO.FS.readFile path) == recoveryCorpus then return 0
    IO.eprintln s!"stale release manifest recovery corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, mutant) in variants do
      if let some fixture := fixtures.find? (fun f => mutant f != evaluate f) then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed release manifest write variant: {label}"
        return 2
    let some witness := fixtures.find? (fun fixture =>
        match fixture.mode with
        | .write (.shortReturn _) =>
          finishAtomic canonical fixture.before (.write .complete) fixture.replaceOK !=
            finishAtomic canonical fixture.before fixture.mode fixture.replaceOK
        | _ => false) | do
      IO.eprintln "missed atomic manifest variant: replace_after_a_short_write"
      return 2
    IO.println s!"replace_after_a_short_write: {witness.id}"
    let some (_, name, _) := recoveryCases.find? (fun (before, _, cut) =>
      let stopped := interruptedState canonical before cut
      retryRecovery canonical { stopped with stage := .foreign } != retryRecovery canonical stopped) | do
      IO.eprintln "missed manifest recovery variant: lose_stage_marker"
      return 2
    IO.println s!"lose_stage_marker: {name}"
    let expected : Bytes := [4, 3]
    let extended := expected ++ [2]
    unless extended.take expected.length = expected &&
        (checksumProbe expected (.regular extended)).result == .mismatch do
      IO.eprintln "missed manifest readback variant: read_only_expected_length"
      return 2
    IO.println "read_only_expected_length: extra_byte_after_exact_prefix"
    let longer := extended ++ [1]
    unless (checksumProbe expected (.regular longer) (bounded := false)).requested == some longer.length &&
        (checksumProbe expected (.regular longer)).requested == some (expected.length + 1) do
      IO.eprintln "missed manifest readback variant: read_entire_file"
      return 2
    IO.println "read_entire_file: several_extra_bytes_after_exact_prefix"
    unless (checksumProbe expected .fifo false).result == .waitingForWriter &&
        (checksumVerification expected (.regular expected) .fifo).result == .mismatch do
      IO.eprintln "missed manifest readback variant: block_opening_replacement_fifo"
      return 2
    IO.println "block_opening_replacement_fifo: replaced_after_preflight"
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_manifest_write --output PATH | --check PATH | --output-recovery PATH | --check-recovery PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseManifestWriteAuditMain

def main := ReleaseOracle.Cli.ReleaseManifestWriteAuditMain.main
