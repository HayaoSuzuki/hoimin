import ReleaseOracle.ReleaseVersionWriteModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseVersionWriteAuditMain

open ReleaseOracle.ReleaseVersionWrite

private structure Fixture where
  id : String
  attempt : Attempt
  retry : Bool := false

private def changed (file : File) (change : Document → Document) : Disk :=
  match baseline file with
  | .document doc => setFile baseline file (.document (change doc))
  | other => setFile baseline file other

private def oneWrite (file : File) (transfer : Transfer) : File → Transfer :=
  setFile (fun _ => .saved) file transfer

private def oneRead (edit : Edit) (replacement : Contents) : Edit → Option Contents :=
  fun key => if key = edit then some replacement else none

private def fixtureCases : List Fixture := [
  ⟨"stable_success_is_idempotent", regular, true⟩,
  ⟨"dev_renders_cargo_and_python_versions_and_normalizes_line_endings", { regular with
    request := .dev
    disk := fun file => match baseline file with
      | .document doc => .document { doc with ending := .crlf }
      | other => other }, true⟩,
  ⟨"invalid_version_precedes_absent_manifest", { regular with
    request := .invalid, disk := setFile baseline .cargoManifest .absent }, false⟩,
  ⟨"absent_python_lock_rejects_entire_plan", { regular with disk := setFile baseline .pythonLock .absent }, false⟩,
  ⟨"invalid_utf8_cargo_lock_rejects_entire_plan", { regular with disk := setFile baseline .cargoLock .invalidUtf8 }, false⟩,
  ⟨"intervening_comment_makes_workspace_version_unrecognizable", { regular with
    disk := changed .cargoManifest (fun doc => { doc with rows := doc.rows.map (fun row => { row with adjacent := false }) }) }, false⟩,
  ⟨"duplicate_core_entry_rejects_entire_plan", { regular with
    disk := changed .cargoLock (fun doc => { doc with rows := doc.rows ++ [{ target := .core }] }) }, false⟩,
  ⟨"missing_final_edit_rejects_entire_plan", { regular with
    disk := changed .pythonLock (fun doc => { doc with rows := [] }) }, false⟩,
  ⟨"empty_existing_version_is_not_an_edit_match", { regular with
    disk := changed .pythonManifest (fun doc => { doc with rows := doc.rows.map (fun row => { row with version := "" }) }) }, false⟩,
  ⟨"matching_text_in_multiline_string_is_edited", { regular with disk := changed .cargoManifest (fun doc =>
    { doc with rows := [{ target := .workspace, adjacent := false }, { target := .workspace, inLiteral := true }] }) }, false⟩,
  ⟨"late_cargo_lock_read_failure_also_rejects_plan", { regular with readOverride := oneRead .core .absent }, false⟩,
  ⟨"late_cargo_lock_decode_failure_also_rejects_plan", { regular with readOverride := oneRead .python .invalidUtf8 }, false⟩,
  ⟨"different_successful_later_read_does_not_replace_cached_plan", { regular with
    readOverride := oneRead .core (.document ⟨[], .lf, false⟩) }, false⟩,
  ⟨"same_input_package_order_is_preserved", { regular with
    disk := changed .cargoLock (fun doc => { doc with rows := doc.rows.reverse }) }, false⟩,
  ⟨"first_write_refused_leaves_all_files", { regular with transfer := oneWrite .cargoManifest .refused }, true⟩,
  ⟨"second_write_refused_leaves_only_cargo_manifest_updated", { regular with transfer := oneWrite .pythonManifest .refused }, true⟩,
  ⟨"third_write_refused_leaves_two_manifests_updated", { regular with transfer := oneWrite .cargoLock .refused }, true⟩,
  ⟨"truncated_cargo_lock_prevents_retry", { regular with transfer := oneWrite .cargoLock .truncated }, true⟩,
  ⟨"prefix_of_cargo_lock_prevents_retry", { regular with transfer := oneWrite .cargoLock .wrotePrefix }, true⟩,
  ⟨"full_cargo_lock_write_can_report_failure", { regular with transfer := oneWrite .cargoLock .savedThenFailed }, true⟩,
  ⟨"full_final_write_can_report_failure", { regular with transfer := oneWrite .pythonLock .savedThenFailed }, true⟩,
  ⟨"retry_with_intact_version_records_cannot_restore_lost_data", { regular with transfer := oneWrite .pythonLock .lostTrailingData }, true⟩,
  ⟨"dev_retry_repairs_mixed_manifest_versions", { regular with request := .dev, transfer := oneWrite .pythonLock .refused }, true⟩,
  ⟨"shared_manifest_and_lock_keep_the_last_path_plan", sharedCargoAndUv, true⟩,
  ⟨"first_write_updates_shared_lock_before_its_turn", { sharedCargoAndUv with
    transfer := oneWrite .pythonManifest .refused }, true⟩,
  ⟨"refused_final_write_leaves_shared_manifest_update", { sharedCargoAndUv with
    transfer := oneWrite .pythonLock .refused }, false⟩,
  ⟨"truncate_shared_lock_also_truncates_manifest", { sharedCargoAndUv with
    transfer := oneWrite .pythonLock .truncated }, true⟩,
  ⟨"shared_locks_use_independent_plans_even_after_full_write_error", {
    (sharing .cargoLock [.pythonLock]) with
    request := .dev
    transfer := oneWrite .pythonLock .savedThenFailed }, true⟩,
  ⟨"shared_three_paths_use_the_last_of_three_plans",
    sharing .cargoManifest [.pythonManifest, .pythonLock], true⟩,
  ⟨"rejected_shared_path_plan_leaves_all_bytes", { sharedCargoAndUv with
    readOverride := oneRead .lockProject .absent }, false⟩,
  ⟨"permuted_identity_labels_keep_independent_files", { regular with
    layout := fun file => match file with
      | .cargoManifest => .pythonLock
      | .pythonLock => .cargoManifest
      | other => other }, false⟩
]

private def overlapCases : List (Fixture × Request) := [
  (⟨"overlapping_distinct_versions_mix_files", { regular with request := .dev }, false⟩, .stable),
  (⟨"overlapping_same_version_converges", { regular with request := .dev }, false⟩, .dev)
]

private def recoveryFixture : Fixture :=
  ⟨"retry_after_staged_replacement_stops", { regular with request := .dev }, false⟩

private def fileName : File → String
  | .cargoManifest => "Cargo.toml" | .pythonManifest => "pyproject.toml"
  | .cargoLock => "Cargo.lock" | .pythonLock => "uv.lock"

private def editName : Edit → String
  | .workspace => "workspace" | .project => "project" | .cli => "cli"
  | .core => "core" | .python => "python" | .lockProject => "lock_project"

private def requestName : Request → String
  | .stable => "1.2.3" | .dev => "1.2.3-dev.7" | .invalid => "invalid"

private def transferName : Transfer → String
  | .saved => "saved" | .refused => "refused" | .truncated => "truncated" | .wrotePrefix => "wrote_prefix"
  | .lostTrailingData => "lost_trailing_data" | .savedThenFailed => "saved_then_failed"

private def errorName : Error → String
  | .invalidVersion => "invalid_version"
  | .missingFile file => "missing_file:" ++ fileName file
  | .invalidEncoding file => "invalid_encoding:" ++ fileName file
  | .wrongCount edit => "wrong_count:" ++ editName edit
  | .writeFailed file => "write_failed:" ++ fileName file

private def rowJson (row : Row) : Lean.Json := Lean.Json.mkObj [
  ("target", .str (editName row.target)), ("version", .str row.version),
  ("adjacent", Lean.toJson row.adjacent), ("in_literal", Lean.toJson row.inLiteral)]

private def contentsJson : Contents → Lean.Json
  | .document doc => Lean.Json.mkObj [
    ("kind", .str "document"), ("crlf", Lean.toJson (doc.ending == .crlf)),
    ("trailing_data", Lean.toJson doc.trailingData), ("rows", .arr (doc.rows.map rowJson).toArray)]
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .invalidUtf8 => Lean.Json.mkObj [("kind", .str "invalid_utf8")]
  | .fragment => Lean.Json.mkObj [("kind", .str "fragment")]

private def diskJson (disk : Disk) : Lean.Json :=
  Lean.Json.mkObj (files.map fun file => (fileName file, contentsJson (disk file)))

private def resultName (observed : Observation) : String :=
  observed.issue.map errorName |>.getD "updated"

private def observationJson (observed : Observation) : Lean.Json := Lean.Json.mkObj [
  ("disk", diskJson observed.disk), ("reads", Lean.toJson (observed.reads.map editName)),
  ("writes", Lean.toJson (observed.writes.map fileName)),
  ("result", .str (resultName observed))]

/-- Layout values are equality labels. The corpus points to the first real
    path of each class so replay can create all links after creating files. -/
private def sharedPaths (layout : Layout) : List (String × Lean.Json) :=
  files.filterMap fun file =>
    let representative := (files.find? (fun candidate => layout candidate == layout file)).getD file
    if representative = file then none else some (fileName file, .str (fileName representative))

private def sourcesJson (disk : Disk) (references : List (String × Disk)) : Lean.Json :=
  let source (file : File) := (references.find? (fun (_, candidate) => candidate file == disk file))
    |>.map Prod.fst |>.getD "neither"
  Lean.Json.mkObj (files.map fun file => (fileName file, .str (source file)))

private def overlapJson (attempt : Attempt) (second : Request) : Lean.Json :=
  match overlapAfterCargoWrite attempt.disk attempt.request second with
  | .error error => Lean.Json.mkObj [("prepare_error", .str (errorName error))]
  | .ok (finished, middle) =>
    let firstReference := stamp attempt
    let secondReference := stamp { attempt with request := second }
    Lean.Json.mkObj [("second_version", .str (requestName second)),
      ("first_result", .str (resultName finished)), ("second_result", .str (resultName middle)),
      ("final_sources", sourcesJson finished.disk [("first", firstReference.disk), ("second", secondReference.disk)])]

private def stageName : Staged.Stage → String
  | .missing => "missing"
  | .empty => "empty"
  | .marked _ => "marked"
  | .occupied => "occupied"

private def stageCases : List (String × Staged.Stage) := [
  ("empty", .empty), ("marked_draft", .marked [.cargoLock]),
  ("unmarked_occupied", .occupied), ("unexpected_in_marked", .occupied),
  ("linked_draft", .occupied)]

private def stageCasesJson : Lean.Json := .arr (stageCases.map fun (input, stage) =>
  let result := Staged.openStage stage
  Lean.Json.mkObj [("input", .str input), ("updated", .bool result.isSome),
    ("after", .str (stageName ((result.map Staged.closeStage).getD stage))) ]).toArray

private def recoveryJson (attempt : Attempt) : Lean.Json :=
  let references := [("original", attempt.disk), ("updated", (stamp attempt).disk)]
  let expected (disk : Disk) : List (String × Lean.Json) :=
    let retried := stamp { attempt with disk }
    [("before_retry", sourcesJson disk references), ("retry_result", .str (resultName retried)),
      ("retry_sources", sourcesJson retried.disk references)]
  let failures := files.flatMap fun file => [false, true].map fun installed =>
    let stopped := stagedReplacementError attempt file installed
    Lean.Json.mkObj ([("file", .str (fileName file)), ("installed", Lean.toJson installed),
      ("result", .str (resultName stopped))] ++ expected stopped.disk)
  let exits := (List.range (files.length + 1)).map fun count =>
    let (stopped, abandoned) := stagedProcessExit attempt count
    let retriedStage := (Staged.openStage (.marked abandoned)).map Staged.closeStage
    Lean.Json.mkObj ([("completed", Lean.toJson count),
      ("abandoned", Lean.toJson (abandoned.map fileName)),
      ("after_retry_stage", .str (stageName (retriedStage.getD (.marked abandoned))))] ++ expected stopped.disk)
  let (interrupted, abandoned) := stagedProcessExit attempt 1
  let afterDiscard := Staged.discardPrefix abandoned 1
  let remaining := match afterDiscard with | .marked leftovers => leftovers | _ => []
  let retryStage := (Staged.openStage afterDiscard).map Staged.closeStage
  let reclaimed := Lean.Json.mkObj [("first_installations", Lean.toJson (1 : Nat)),
    ("before_retry", sourcesJson interrupted.disk references),
    ("remaining", Lean.toJson (remaining.map fileName)),
    ("retry_version", .str (requestName .stable)),
    ("after_retry_stage", .str (stageName (retryStage.getD afterDiscard)))]
  Lean.Json.mkObj [("failures", .arr failures.toArray), ("exits", .arr exits.toArray),
    ("interrupted_reclaim", reclaimed), ("stage_cases", stageCasesJson)]

private def lockedOverlapJson (attempt : Attempt) (second : Request) : Lean.Json :=
  let original := attempt.disk
  let firstDraft := (stamp attempt).disk
  let locked := (Staged.acquire ⟨none, original⟩ attempt.request).2
  let firstReplacement := Staged.install locked firstDraft 1
  let (admission, whileBusy) := Staged.acquire firstReplacement second
  let firstCompleted := Staged.release (Staged.install whileBusy firstDraft files.length)
  let retry := (Staged.acquire firstCompleted second).2
  let secondDraft := (stamp { attempt with request := second, disk := retry.disk }).disk
  let secondCompleted := Staged.install retry secondDraft files.length
  Lean.Json.mkObj [
    ("first_version", .str (requestName attempt.request)),
    ("second_version", .str (requestName second)),
    ("competing_result", .str (if admission == .busy then "busy" else "acquired")),
    ("while_busy", sourcesJson whileBusy.disk [("original", original), ("first", firstDraft)]),
    ("after_first", sourcesJson firstCompleted.disk [("first", firstDraft)]),
    ("after_retry", sourcesJson secondCompleted.disk [("second", secondDraft)])]

private structure TextFixture where
  id : String
  request : Request
  mixed : Bool
  interrupted : Option Nat := none

private def textFixtures : List TextFixture := [
  ⟨"stable_crlf", .stable, false, none⟩,
  ⟨"dev_mixed_without_final_newline", .dev, true, none⟩,
  ⟨"dev_mixed_after_two_replacements", .dev, true, some 2⟩
]

private def unbound (text : String) : Formatted.Line := { leading := text }

private def versionToken (edit : Edit) (leading trailing : String) : Formatted.Line :=
  { leading, field := some (edit, "0.16.0"), trailing }

private def cargoPackage (name : String) (edit : Edit) : List Formatted.Line :=
  [unbound "[[package]]", unbound s!"name = \"{name}\"", versionToken edit "version = \"" "\""]

private def textTemplate : File → List Formatted.Line
  | .cargoManifest => [
    unbound "# Cargo release metadata", unbound "[workspace.package]",
    versionToken .workspace "version  =  \"" "\"  # ワークスペースの版番号",
    unbound "[workspace.metadata.documentation]", unbound "example = '''",
    unbound "[workspace.package]", unbound "version = \"0.16.0\"", unbound "'''"]
  | .pythonManifest => [
    unbound "[project]", unbound "name = 'hoimin'",
    versionToken .project "'version' = '" "'  # Python release",
    unbound "[tool.hoimin.documentation]", unbound "example = \"\"\"",
    unbound "version = '0.16.0'", unbound "\"\"\""]
  | .cargoLock =>
    [unbound "version = 4", unbound "[[package]]", unbound "name = 'external'",
      unbound "version = '0.16.0'"] ++ cargoPackage "hoimin-cli" .cli ++
    cargoPackage "hoimin-core" .core ++
    cargoPackage "hoimin-python" .python
  | .pythonLock => [
    unbound "version = 1", unbound "[[package]]", unbound "name = 'external'",
    unbound "version = '0.16.0'", unbound "[[package]]", unbound "name = 'hoimin'",
    versionToken .lockProject "version = '" "' # keep the final comment"]

private def TextFixture.source (fixture : TextFixture) (file : File) : List Formatted.Line :=
  let lines := textTemplate file
  lines.mapIdx fun index line => { line with terminator :=
    if !fixture.mixed then .crlf else if index + 1 == lines.length then .eof
    else if index % 2 == 0 then .crlf else .lf }

private def textDiskJson (text : File → String) : Lean.Json :=
  Lean.Json.mkObj (files.map fun file => (fileName file, .str (text file)))

private def TextFixture.json (fixture : TextFixture) : Lean.Json :=
  let source := fun file => Formatted.renderDocument (fixture.source file)
  let updated := fun file => Formatted.renderDocument (Formatted.updateDocument fixture.request (fixture.source file))
  Lean.Json.mkObj [
    ("id", .str fixture.id), ("version", .str (requestName fixture.request)),
    ("input", textDiskJson source), ("expected", textDiskJson updated),
    ("interrupt_after", Lean.toJson fixture.interrupted),
    ("before_retry", (fixture.interrupted.map fun count =>
      textDiskJson (Staged.installPrefix source updated count)).getD .null)]

private def fixtureJson (fixture : Fixture) (extra : List (String × Lean.Json) := []) : Lean.Json :=
  let attempt := fixture.attempt
  let observed := stamp attempt
  let retry := if fixture.retry then observationJson
    (stamp { request := attempt.request, disk := observed.disk, layout := attempt.layout }) else .null
  let linked := sharedPaths attempt.layout
  Lean.Json.mkObj ([("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("version", .str (requestName attempt.request)), ("initial", diskJson attempt.disk),
    ("read_overrides", Lean.Json.mkObj (edits.filterMap (fun edit =>
      (attempt.readOverride edit).map (fun content => (editName edit, contentsJson content))))),
    ("transfers", Lean.Json.mkObj (files.map (fun file => (fileName file, .str (transferName (attempt.transfer file)))))),
    ("expected", observationJson observed), ("retry_expected", retry)] ++
    (if linked.isEmpty then [] else [("shared_paths", Lean.Json.mkObj linked)]) ++
    extra)

private def corpus : String :=
  let observations := fixtureCases.map (fun fixture => fixtureJson fixture) ++
    overlapCases.map (fun (fixture, second) => fixtureJson fixture [("overlap", overlapJson fixture.attempt second)]) ++
    [fixtureJson recoveryFixture [
      ("replacement_recovery", recoveryJson recoveryFixture.attempt),
      ("locked_overlap", lockedOverlapJson recoveryFixture.attempt .stable),
      ("text_fixtures", .arr (textFixtures.map TextFixture.json).toArray)]]
  String.join (observations.map fun observation => observation.compress ++ "\n")

private def variants : List (String × (Attempt → Observation)) := [
  ("ignore_cached_reread_fault", fun attempt => stamp { attempt with readOverride := fun edit =>
    if edit == .core || edit == .python then none else attempt.readOverride edit }),
  ("rollback_persisted_prefix", fun attempt =>
    let actual := stamp attempt
    if actual.issue.isSome then { actual with disk := attempt.disk } else actual),
  ("treat_every_path_as_a_distinct_file", fun attempt => stamp { attempt with layout := id }),
  ("treat_failed_write_as_no_effect", fun attempt => stamp { attempt with
    transfer := fun file => if attempt.transfer file = .saved then .saved else .refused })
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release version write corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluate) in variants do
      if let some witness := fixtureCases.find? (fun f => observationJson (evaluate f.attempt) != observationJson (stamp f.attempt)) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release version write variant: {name}"
        return 2
    for (fixture, second) in overlapCases do
      let first := fixture.attempt.request
      let disk := fixture.attempt.disk
      let sequential := stamp { request := second, disk := (stamp fixture.attempt).disk }
      match overlapAfterCargoWrite disk first second with
      | .error _ => return 2
      | .ok (overlapped, _) =>
        let sameDisk := diskJson overlapped.disk == diskJson sequential.disk
        if sameDisk != (first == second) then
          IO.eprintln s!"unexpected overlap result: {fixture.id}"
          return 2
        if !sameDisk then IO.println s!"assuming_serial_execution: {fixture.id}"
    let before := stagedReplacementError recoveryFixture.attempt .cargoManifest false
    let after := stagedReplacementError recoveryFixture.attempt .cargoManifest true
    if diskJson before.disk == diskJson after.disk then
      IO.eprintln "missed staged replacement variant: ignore_completed_replacement"
      return 2
    IO.println "ignore_completed_replacement: Cargo.toml"
    let prior := Staged.Stage.marked [.cargoLock]
    if (Staged.openStage prior).map Staged.closeStage == some prior then
      IO.eprintln "missed staging recovery variant: keep_abandoned_drafts"
      return 2
    IO.println "keep_abandoned_drafts: Cargo.lock"
    let newlineVariants : List (String × (Formatted.Terminator → Formatted.Terminator)) := [
      ("normalize_crlf", fun ending => if ending == .crlf then .lf else ending),
      ("add_final_newline", fun ending => if ending == .eof then .lf else ending)]
    for (name, convert) in newlineVariants do
      let differs := fun fixture : TextFixture => files.any fun file =>
        let text := fixture.source file
        let mutant := text.map fun line => { line with terminator := convert line.terminator }
        Formatted.renderDocument (Formatted.updateDocument fixture.request mutant) !=
          Formatted.renderDocument (Formatted.updateDocument fixture.request text)
      if let some witness := textFixtures.find? differs then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed text preservation variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_version_write --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseVersionWriteAuditMain

def main := ReleaseOracle.Cli.ReleaseVersionWriteAuditMain.main
