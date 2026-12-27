import ReleaseOracle.SbomFinalizeModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SbomFinalizeAuditMain

open ReleaseOracle.SbomFinalize

private def serial (caller : Caller) (write := Write.valid) (replaceOK := true) (unlinkOK := true) : List Event :=
  [⟨caller, .write write⟩, ⟨caller, .validate⟩, ⟨caller, .replace replaceOK⟩, ⟨caller, .unlink unlinkOK⟩]

private def fixtures : List (String × List Event) := [
  ("one_successful_rename", serial .a),
  ("serial_replacement_keeps_last_document", serial .a ++ serial .b),
  ("validated_candidate_replaced_with_other_valid_document", foreignReplacement),
  ("validated_candidate_replaced_with_invalid_document", invalidReplacement),
  ("validated_candidate_replaced_with_partial_write", [⟨.a, .write .valid⟩, ⟨.a, .validate⟩,
    ⟨.b, .write .prefixFailure⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩, ⟨.b, .unlink true⟩]),
  ("overwrite_before_validation_causes_artifact_mismatch", [⟨.a, .write .valid⟩, ⟨.b, .write .valid⟩,
    ⟨.a, .validate⟩, ⟨.a, .unlink true⟩, ⟨.b, .validate⟩, ⟨.b, .unlink true⟩]),
  ("late_success_cleanup_removes_other_candidate", lateCleanup),
  ("failed_write_cleanup_removes_other_candidate", [⟨.a, .write .valid⟩, ⟨.b, .write .refused⟩,
    ⟨.b, .unlink true⟩, ⟨.a, .validate⟩, ⟨.a, .unlink true⟩]),
  ("refused_write_leaves_other_candidate_until_cleanup", [⟨.a, .write .valid⟩, ⟨.b, .write .refused⟩,
    ⟨.a, .validate⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩, ⟨.b, .unlink true⟩]),
  ("refused_write_leaves_candidate_for_validated_caller", [⟨.a, .write .valid⟩, ⟨.a, .validate⟩,
    ⟨.b, .write .refused⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩, ⟨.b, .unlink true⟩]),
  ("partial_write_can_be_read_before_cleanup", [⟨.a, .write .valid⟩, ⟨.b, .write .prefixFailure⟩,
    ⟨.a, .validate⟩, ⟨.a, .unlink true⟩, ⟨.b, .unlink true⟩]),
  ("invalid_document_preserves_existing_release_file", [⟨.a, .write .invalid⟩, ⟨.a, .validate⟩, ⟨.a, .unlink true⟩]),
  ("rename_failure_preserves_existing_release_file", serial .a .valid false),
  ("cleanup_error_after_success_leaves_published_document", serial .a .valid true false),
  ("cleanup_error_masks_validation_failure", [⟨.a, .write .invalid⟩, ⟨.a, .validate⟩, ⟨.a, .unlink false⟩])
]

private def privateOnly : List (String × List Event) := [
  ("late_cleanup_leaves_the_other_candidate_available", lateCleanup.dropLast ++
    [⟨.b, .replace true⟩, ⟨.b, .unlink true⟩]),
  ("failed_write_cleanup_leaves_the_other_candidate_available", [⟨.a, .write .valid⟩,
    ⟨.b, .write .refused⟩, ⟨.b, .unlink true⟩, ⟨.a, .validate⟩, ⟨.a, .replace true⟩, ⟨.a, .unlink true⟩]),
  ("cleanup_failure_after_another_caller_replaces_output", [⟨.a, .write .valid⟩, ⟨.a, .validate⟩,
    ⟨.a, .replace true⟩, ⟨.b, .write .valid⟩, ⟨.b, .validate⟩, ⟨.b, .replace true⟩,
    ⟨.a, .unlink false⟩, ⟨.b, .unlink true⟩]),
  ("refused_replacement_leaves_the_other_candidate_available", [⟨.a, .write .valid⟩,
    ⟨.a, .validate⟩] ++ serial .b .valid false ++ [⟨.a, .replace true⟩, ⟨.a, .unlink true⟩])
]

private def callerName : Caller → String | .a => "a" | .b => "b"

private def layoutName : Layout → String | .shared => "shared" | .privatePaths => "private"

private def documentName : Document → String
  | .file owner valid => (if valid then "valid_" else "invalid_") ++ callerName owner
  | .fragment => "prefix"

private def operationName : Operation → String
  | .write .valid => "write_valid"
  | .write .invalid => "write_invalid"
  | .write .prefixFailure => "write_prefix"
  | .write .refused => "write_refused"
  | .validate => "validate"
  | .replace true => "replace"
  | .replace false => "replace_refused"
  | .unlink true => "unlink"
  | .unlink false => "unlink_refused"

private def status (name : String) : Lean.Json := Lean.Json.mkObj [("result", .str name)]

private def terminal : Phase → Except String Lean.Json
  | .waiting => .ok (status "not_started")
  | .done result => .ok <| match result with
    | .published checked moved => Lean.Json.mkObj [("result", .str "published"),
      ("checked", .str (documentName checked)), ("moved", .str (documentName moved))]
    | .writeFailed => status "write_failed"
    | .missingCandidate => status "missing_candidate"
    | .invalidDocument => status "invalid_document"
    | .otherArtifact => status "other_artifact"
    | .renameFailed => status "rename_failed"
    | .cleanupFailed => status "cleanup_failed"
  | _ => .error "unfinished finalizer"

private def observe (layout : Layout) (events : List Event) : Except String Lean.Json := do
  let some final := run layout initial events | throw "inapplicable event"
  let a ← terminal (final.phase .a)
  let b ← terminal (final.phase .b)
  let candidate := fun caller => (final.candidates caller).map documentName |>.getD "absent"
  return Lean.Json.mkObj [("a", a), ("b", b),
    ("candidate_a", .str (candidate .a)), ("candidate_b", .str (candidate .b)),
    ("published", .str (final.published.map documentName |>.getD "original"))]

private def render (layout : Layout) (id : String) (events : List Event) (expected : Lean.Json) : String :=
  (Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str id), ("layout", .str (layoutName layout)), ("events", .arr (events.map fun e => Lean.Json.mkObj [
      ("caller", .str (callerName e.caller)), ("action", .str (operationName e.operation))]).toArray),
    ("expected", expected)]).compress ++ "\n"

private def corpus : Except String String := do
  let shared ← fixtures.mapM fun (id, events) => do
    let expected ← (observe .shared events).mapError (fun reason => s!"{id}: {reason}")
    return render .shared id events expected
  -- A different validation result can change the next operation. Replay a
  -- shared schedule verbatim only when both layouts admit the whole history.
  let comparable := fixtures.filterMap fun (id, events) =>
    (observe .privatePaths events).toOption.map (render .privatePaths id events)
  let isolated ← privateOnly.mapM fun (id, events) => do
    let expected ← (observe .privatePaths events).mapError (fun reason => s!"{id}: {reason}")
    return render .privatePaths id events expected
  return String.join (shared ++ comparable ++ isolated)

private def convert (transform : Operation → Operation) (events : List Event) : List Event :=
  events.map (fun event => { event with operation := transform event.operation })

private def variants : List (String × (List Event → Except String Lean.Json)) := [
  ("assume_private_temp_paths", observe .privatePaths),
  ("collapse_refusal_and_partial_write", fun events => observe .shared <| convert (fun op =>
    match op with | .write .refused => .write .prefixFailure | other => other) events),
  ("ignore_cleanup_failure", fun events => observe .shared <| convert (fun op =>
    match op with | .unlink false => .unlink true | other => other) events)
]

private def recoveryCuts : List (String × ExitPoint) :=
  [("during-write", .duringWrite 1), ("before-replace", .beforeReplace), ("after-replace", .afterReplace)]

private def recoveryStateJson (state : RecoveryState) : Lean.Json :=
  let report := if state.published = [0] then "prior" else if state.published = [1] then "first" else "retry"
  let draft := match (state.slots .a).draft with
    | .absent => Lean.Json.mkObj [("kind", .str "absent")]
    | .marked => Lean.Json.mkObj [("kind", .str "marked")]
    | .prefix count => Lean.Json.mkObj [("kind", .str "partial"), ("count", Lean.toJson count)]
    | .complete => Lean.Json.mkObj [("kind", .str "complete")]
    | .unowned => Lean.Json.mkObj [("kind", .str "unowned")]
  Lean.Json.mkObj [("report", .str report), ("stage", draft)]

private def recoveryCorpus : Except String String := do
  let rows ← recoveryCuts.mapM fun (label, cut) => do
    let initial : RecoveryState := ⟨fun _ => ⟨true, .marked⟩, [0]⟩
    let stopped := exitFinalization initial .a [1] cut
    let some claimed := beginRecovery stopped .a | throw s!"could not reclaim: {label}"
    let rebuilt := finishRecovery claimed .a [2]
    let options := match cut with
      | .duringWrite count => [("write_count", Lean.toJson count)]
      | _ => []
    return (Lean.Json.mkObj ([("schema", Lean.toJson (1 : Nat)), ("id", .str label),
      ("cut", .str label), ("after_exit", recoveryStateJson stopped),
      ("after_retry", recoveryStateJson rebuilt)] ++ options)).compress ++ "\n"
  return String.join rows

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  let .ok rows := corpus | do
    if let .error reason := corpus then IO.eprintln reason
    return 2
  let .ok recovery := recoveryCorpus | do
    if let .error reason := recoveryCorpus then IO.eprintln reason
    return 2
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path rows
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == rows then return 0
    IO.eprintln s!"stale SBOM finalization corpus: {path}"
    return 1
  | ["--output-recovery", path] =>
    IO.FS.writeFile path recovery
    return 0
  | ["--check-recovery", path] =>
    if (← IO.FS.readFile path) == recovery then return 0
    IO.eprintln s!"stale SBOM recovery corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluate) in variants do
      let witness := fixtures.find? fun (_, events) =>
        match evaluate events, observe .shared events with
        | .ok changed, .ok actual => changed != actual
        | _, _ => false
      if let some (id, _) := witness then IO.println s!"{name}: {id}"
      else
        IO.eprintln s!"missed SBOM finalization variant: {name}"
        return 2
    let active : RecoveryState := ⟨fun _ => ⟨true, .complete⟩, [0]⟩
    let ignored := beginRecovery { active with slots := fun _ => ⟨false, .complete⟩ } .a
    unless (beginRecovery active .a).isNone && ignored.isSome do
      IO.eprintln "missed SBOM recovery variant: reclaim_live_draft"
      return 2
    IO.println "reclaim_live_draft: active slot"
    return 0
  | _ =>
    IO.eprintln "usage: generate_sbom_finalize --output PATH | --check PATH | --output-recovery PATH | --check-recovery PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SbomFinalizeAuditMain

def main := ReleaseOracle.Cli.SbomFinalizeAuditMain.main
