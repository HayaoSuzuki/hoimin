import ReleaseOracle.SbomCaptureModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SbomCaptureAuditMain

open ReleaseOracle.SbomCapture

deriving instance Lean.ToJson for Lock, Sidecar, Body, Write, Output
deriving instance Lean.ToJson for Recovery.Published, Recovery.Draft
deriving instance Lean.ToJson for LockRecovery.Live, LockRecovery.Snapshot, LockRecovery.Draft
deriving instance Lean.ToJson for Isolation.Bytes

private def regular : Attempt := {
  stale := List.replicate memberCount .file
  generated := List.replicate memberCount .file
}

private def directFixtures : List (String × Attempt) := [
  ("regular_capture", regular),
  ("lock_changed_after_successful_commands", { regular with lock := .changed }),
  ("lock_deleted_after_successful_commands", { regular with lock := .missing }),
  ("lock_deleted_before_cargo_error", { regular with lock := .missing, body := .cargoFailure }),
  ("lock_changed_before_invalid_json", { regular with lock := .changed, body := .badBom }),
  ("wrong_generator_removes_stale_files", { regular with body := .wrongVersion, generated := List.replicate memberCount .missing }),
  ("missing_new_bom_does_not_use_stale_file", { regular with body := .missingBom, generated := [.missing, .file, .file] }),
  ("rustc_error_removes_generated_documents", { regular with body := .rustcFailure }),
  ("stale_directory_stops_preclean", { regular with stale := [.file, .blocked, .file] }),
  ("private_lock_inspection_failure_preserves_checkout", { regular with lock := .changed, inspectOK := false }),
  ("private_sidecar_does_not_mask_cargo_error", { regular with
    lock := .changed, body := .cargoFailure, generated := [.file, .blocked, .file] }),
  ("private_sidecar_does_not_mask_changed_lock", { regular with
    lock := .changed, generated := [.file, .blocked, .file] }),
  ("output_parent_is_file", { regular with write := .mkdirFailed }),
  ("output_write_before_bytes", { regular with write := .failed }),
  ("empty_draft_keeps_output", { regular with write := .truncated }),
  ("draft_prefix_keeps_output", { regular with write := .prefixWritten }),
  ("complete_draft_followed_by_exception", { regular with write := .stagedWithoutSuccess }),
  ("replacement_failure_keeps_output", { regular with write := .replaceFailed }),
  ("completed_replacement_followed_by_exception", { regular with write := .writtenWithoutSuccess }),
  ("reject_cargo_lock_output", aliasAttempt .lock),
  ("reject_sidecar_output", aliasAttempt (.sidecar 0)),
  ("reject_alias_before_cargo_failure", { (aliasAttempt .lock) with lock := .changed, body := .cargoFailure })
]

private structure Fixture where
  id : String
  attempt : Attempt
  hardlinked : Bool := false

private def fixtures : List Fixture :=
  directFixtures.map (fun (id, attempt) => Fixture.mk id attempt false) ++
    [{ id := "distinct_output_path_hardlinks_lock", attempt := aliasAttempt .lock, hardlinked := true },
     { id := "distinct_output_path_hardlinks_sidecar", attempt := aliasAttempt (.sidecar 0), hardlinked := true }]

private def bodyName : Body → String
  | .complete => "complete"
  | .wrongVersion => "wrongVersion"
  | .cargoFailure => "cargoFailure"
  | .missingBom => "missingBom"
  | .badBom => "badBom"
  | .rustcFailure => "rustcFailure"

private def outcomeName : Outcome → String
  | .aliasRejected => "aliasRejected"
  | .precleanFailed => "precleanFailed"
  | .inspectFailed => "inspectFailed"
  | .bodyFailed failure => "bodyFailed:" ++ bodyName failure
  | .changedLock => "changedLock"
  | .mkdirFailed => "mkdirFailed"
  | .writeFailed => "writeFailed"
  | .success => "success"

private def destinationName : Destination → String
  | .separate => "separate"
  | .lock => "lock"
  | .sidecar _ => "cliSidecar"

private def attemptJson (a : Attempt) : Lean.Json := Lean.Json.mkObj [
  ("stale", Lean.toJson a.stale), ("body", Lean.toJson a.body),
  ("lock", Lean.toJson a.lock), ("generated", Lean.toJson a.generated),
  ("inspect_ok", Lean.toJson a.inspectOK),
  ("destination", .str (destinationName a.destination)), ("write", Lean.toJson a.write)]

private def observationJson (result : Observation) : Lean.Json := Lean.Json.mkObj [
  ("result", .str (outcomeName result.result)), ("lock", Lean.toJson result.lock),
  ("sidecars", Lean.toJson result.sidecars), ("output", Lean.toJson result.output)]

private def captureCorpus : String := String.join (fixtures.map fun fixture => (Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
  ("id", .str fixture.id), ("attempt", attemptJson fixture.attempt),
  ("hardlinked", Lean.toJson fixture.hardlinked),
  ("expected", observationJson (capture fixture.attempt))]).compress ++ "\n")

private def checkoutCases : List (String × Checkout.Event) :=
  [("capture", .claim .second), ("version", .stamp)]

private def checkoutCorpus : String := String.join (checkoutCases.map fun (contender, event) =>
  let whileLive := Checkout.step Checkout.live event
  let finished := Checkout.step Checkout.live (.finish .first)
  let retried := finished.bind (Checkout.step · event)
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "checkout-lease"),
    ("contender", .str contender),
    ("blocked", Lean.toJson whileLive.isNone),
    ("cleaned", Lean.toJson (finished.any (fun state => state.sidecar.isNone))),
    ("retry_allowed", Lean.toJson retried.isSome),
    ("version_changed", Lean.toJson (retried.any (fun state => state.version != Checkout.live.version)))
  ]).compress ++ "\n")

private def recoveryJson (state : Recovery.State) : Lean.Json := Lean.Json.mkObj [
  ("output", Lean.toJson state.publicOutput), ("stage", Lean.toJson state.draft)]

private def recoveryCuts : List (String × Recovery.Cut) :=
  [("during-write", .duringWrite), ("before-replace", .beforeReplace), ("after-replace", .afterReplace)]

private def recoveryCorpus : String := String.join (
  ([("absent", Recovery.Published.absent), ("previous", Recovery.Published.previous)]).flatMap
    fun (initial, output) => recoveryCuts.map fun (name, cut) =>
      let afterExit := Recovery.interrupted output cut
      (Lean.Json.mkObj [
        ("schema", Lean.toJson (1 : Nat)), ("mode", .str "output-recovery"),
        ("id", .str (initial ++ "-" ++ name)), ("before", .str initial), ("cut", .str name),
        ("after_exit", recoveryJson afterExit),
        ("after_retry", Lean.toJson ((Recovery.retry afterExit).map recoveryJson))
      ]).compress ++ "\n")

private def lockRecoveryJson (state : LockRecovery.State) : Lean.Json := Lean.Json.mkObj [
  ("live", Lean.toJson state.live), ("snapshot", Lean.toJson state.snapshot), ("draft", Lean.toJson state.draft)]

private def lockRecoveryCases : List (String × LockRecovery.Cut × Bool) := [
  ("during-snapshot", .duringSnapshot, false),
  ("during-cargo-change", .duringCargoChange, false),
  ("during-cargo-delete", .duringCargoDelete, false),
  ("during-restore", .duringRestore, false),
  ("before-lock-replace", .beforeReplace, false),
  ("after-lock-replace", .afterReplace, false),
  ("during-cargo-delete", .duringCargoDelete, true)
]

private def lockRecoveryCorpus : String := String.join (lockRecoveryCases.map fun (name, cut, stamp) =>
  let afterExit := LockRecovery.interrupted cut
  let afterRetry := if stamp then LockRecovery.stampAfterRecovery afterExit else LockRecovery.recover afterExit
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "lock-recovery"),
    ("id", .str (if stamp then "stamp-after-" ++ name else name)),
    ("cut", .str name), ("stamp", Lean.toJson stamp),
    ("after_exit", lockRecoveryJson afterExit),
    ("after_retry", Lean.toJson (afterRetry.map lockRecoveryJson))
  ]).compress ++ "\n")

private def isolationCorpus : String := String.join ([false, true].map fun after =>
  let state := Isolation.observed after
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "workspace-isolation"),
    ("id", .str (if after then "late-after-retry" else "late-before-retry")),
    ("late_after_retry", Lean.toJson after),
    ("checkout", Lean.toJson state.checkout), ("old_workspace", Lean.toJson state.oldWorkspace),
    ("checkout_sidecar", Lean.toJson state.checkoutSidecar), ("old_sidecar", Lean.toJson state.oldSidecar),
    ("report", Lean.toJson state.report)
  ]).compress ++ "\n")

private def corpus : String :=
  captureCorpus ++ checkoutCorpus ++ recoveryCorpus ++ lockRecoveryCorpus ++ isolationCorpus

private def variants : List (String × (Attempt → Observation)) := [
  ("accept_modified_private_lock", fun a =>
    let result := capture a
    if result.result = .changedLock then finish result.sidecars a.write else result),
  ("report_lock_change_before_command_error", fun a =>
    let result := capture a
    if result.result = .bodyFailed a.body && a.lock != .original then { result with result := .changedLock } else result),
  ("accept_aliased_output", fun a =>
    let result := capture a
    if result.result = .aliasRejected then uncheckedFinish (clean a.generated).files a.destination else result),
  ("expose_draft_prefix", fun a =>
    let result := capture a
    if result.result = .writeFailed && a.write = .prefixWritten then { result with output := .prefix } else result)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale SBOM capture corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluate) in variants do
      if let some witness := fixtures.find? (fun f => evaluate f.attempt != capture f.attempt) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed SBOM capture variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_sbom_capture --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SbomCaptureAuditMain

def main := ReleaseOracle.Cli.SbomCaptureAuditMain.main
