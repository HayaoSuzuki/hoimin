import ReleaseOracle.ReleaseStagedAssemblyModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseWheelStageAuditMain

open ReleaseOracle ReleaseOracle.ReleaseWheelStage
open Lean (Json toJson)

private def wheelNames := [Wheel.alpha, .beta, .gamma, .spare]

private def name : Wheel → String
  | .alpha => "alpha.whl" | .beta => "beta.whl" | .gamma => "gamma.whl" | .spare => "spare.whl"

private def releaseName : Wheel → String
  | .alpha => ReleaseAdmission.stableWheel "1.2.3" .linux
  | .beta => "hoimin-1.2.3-cp314-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl"
  | .gamma => ReleaseAdmission.stableWheel "1.2.2" .linux
  | .spare => "spare.whl"

private def content (value : String) : File := .bytes value.toUTF8.data.toList
private def fresh (wheel : Wheel) : File := content ("copied " ++ name wheel)
private def rebuilt (wheel : Wheel) : File := content ("v2 " ++ name wheel)

private def old : Files := fun wheel =>
  if wheel = .gamma || wheel = .spare then content ("prior " ++ name wheel) else .absent

private def platformAttempt := { (ReleasePackage.defaultAttempt .linux) with output := .previous }

private structure NextAttempt where
  order : List Wheel := [.gamma, .alpha, .beta]
  sources : Files := rebuilt
  failAfter : Wheel → Option Nat := fun _ => none
  hasBinary : Bool := true
  hasLicense : Bool := true

private inductive StagedCopyCase | matchesDirect | differsFromDirect

private structure Fixture where
  id : String
  archive : ReleasePackage.Attempt := platformAttempt
  order : List Wheel := [.alpha, .beta, .gamma]
  sources : Files := fresh
  prior : Files := old
  failAfter : Wheel → Option Nat := fun _ => none
  wheelDirectory : Bool := true
  next : Option NextAttempt := none
  binding : Option ReleaseStagedAssembly.Binding := none
  checkStagedCopy : Option StagedCopyCase := none
  copyChanges : List (Wheel × List UInt8) := []

private def interrupted : Fixture := {
  id := "copy_error_truncates_prior_wheel_to_new_prefix"
  order := [.alpha, .gamma, .beta]
  failAfter := fun wheel => if wheel = .gamma then some 4 else none
}

private def stagedForAssembly : Fixture := {
  id := "repaired_wheel_is_accepted_by_checksums"
  order := [.alpha]
  prior := fun _ => .absent
  failAfter := fun _ => some 4
  next := some { order := [.alpha] }
  binding := some ⟨releaseName .alpha, "v2 alpha.whl".toUTF8.data.toList⟩
}

private def fixtures : List Fixture := [
  { id := "missing_wheel_directory_is_an_empty_selection", order := [], wheelDirectory := false },
  { id := "nonmatching_and_nested_files_are_ignored", order := [] },
  { id := "copies_one_wheel_and_keeps_other_outputs", order := [.alpha] },
  { id := "complete_zip_archive_is_preserved_while_staging_wheel", order := [.beta],
    archive := { platformAttempt with platform := .windows } },
  { id := "copies_all_wheels_in_glob_order_and_overwrites_existing", order := [.gamma, .alpha, .beta] },
  { id := "zero_byte_source_truncates_old_wheel", order := [.gamma], sources := update fresh .gamma (.bytes []) },
  { id := "partial_tar_archive_stops_before_glob", archive := ReleasePackage.withSource platformAttempt .license .missing },
  { id := "late_zip_close_error_stops_before_glob_even_with_full_archive",
    archive := { platformAttempt with platform := .windows, closeOK := false } },
  { id := "invalid_version_preserves_old_archive_and_wheels", archive := { platformAttempt with versionOK := false } },
  { id := "missing_source_stops_after_copied_prefix_and_keeps_existing_destination",
    order := [.alpha, .gamma, .beta], sources := update fresh .gamma .absent },
  { id := "directory_matching_wheel_pattern_fails_without_creating_destination",
    sources := update fresh .beta .directory },
  { id := "destination_directory_blocks_copy_and_later_wheels", prior := update old .beta .directory,
    checkStagedCopy := some .matchesDirect },
  { id := "transfer_error_precedes_staged_replacement_of_occupied_directory",
    prior := update old .beta .directory,
    failAfter := fun wheel => if wheel = .beta then some 4 else none,
    checkStagedCopy := some .differsFromDirect },
  { interrupted with checkStagedCopy := some .differsFromDirect },
  { id := "different_glob_order_changes_completed_prefix", order := [.beta, .gamma, .alpha],
    failAfter := fun name => if name = .gamma then some 4 else none },
  { id := "copy_error_before_first_byte_leaves_empty_new_wheel",
    failAfter := fun name => if name = .alpha then some 0 else none,
    checkStagedCopy := some .differsFromDirect },
  { id := "error_after_last_byte_retains_full_wheel_but_stops_cli", order := [.alpha, .beta],
    failAfter := fun name => if name = .beta then some 128 else none,
    checkStagedCopy := some .differsFromDirect },
  { interrupted with
    id := "retry_restarts_in_new_order_and_replaces_previously_copied_wheels"
    next := some {} },
  { interrupted with
    id := "retry_preserves_partial_wheel_removed_from_selection"
    next := some { order := [.spare, .beta] } },
  { interrupted with
    id := "empty_retry_selection_retains_previous_wheel_outputs"
    next := some { order := [] } },
  { interrupted with
    id := "retry_that_fails_again_keeps_only_its_new_prefix"
    next := some { order := [.beta, .gamma, .alpha], failAfter := fun wheel => if wheel = .gamma then some 2 else none } },
  { interrupted with
    id := "retry_missing_source_preserves_the_selected_partial_destination"
    next := some { order := [.gamma, .beta], sources := update rebuilt .gamma .absent } },
  { interrupted with
    id := "retry_binary_preflight_failure_preserves_archive_and_wheels"
    next := some { hasBinary := false } },
  { interrupted with
    id := "retry_archive_body_failure_preserves_archive_and_wheels"
    next := some { hasLicense := false } },
  { id := "retry_after_archive_failure_can_stage_wheels", archive := ReleasePackage.withSource platformAttempt .license .missing,
    next := some {} },
  stagedForAssembly,
  { stagedForAssembly with
    id := "leftover_matching_wheel_is_rejected_as_duplicate"
    order := [.beta] },
  { stagedForAssembly with
    id := "leftover_wheel_from_other_version_is_rejected_as_extra"
    order := [.gamma]
    binding := some ⟨releaseName .alpha, "older build bytes".toUTF8.data.toList⟩ },
  { stagedForAssembly with
    id := "sole_partial_wheel_is_rejected_by_its_report"
    next := some { order := [] } },
  { stagedForAssembly with
    id := "report_for_empty_leftover_wheel_still_fails_file_size_check"
    failAfter := fun _ => some 0
    next := some { order := [] }
    binding := some ⟨releaseName .alpha, []⟩ },
  { stagedForAssembly with
    id := "report_binding_precedes_file_size_check_for_empty_wheel"
    failAfter := fun _ => some 0
    next := some { order := [] } },
  { stagedForAssembly with
    id := "unchanged_wheel_and_matching_report_are_accepted_after_empty_retry"
    order := [.alpha, .beta]
    sources := update fresh .beta .absent
    failAfter := fun _ => none
    next := some { order := [] }
    binding := some ⟨releaseName .alpha, "copied alpha.whl".toUTF8.data.toList⟩ },
  { stagedForAssembly with
    id := "failed_cli_stops_before_checksum_assembly"
    next := none },
  { stagedForAssembly with
    id := "missing_linux_wheel_stops_before_report_validation"
    sources := update fresh .alpha .absent
    next := some { order := [] } },
  { stagedForAssembly with
    id := "matching_wheel_bytes_with_different_report_filename_are_rejected"
    binding := some ⟨releaseName .beta, "v2 alpha.whl".toUTF8.data.toList⟩ },
  { stagedForAssembly with
    id := "matching_directory_name_fails_when_reading_wheel_digest"
    order := []
    prior := update stagedForAssembly.prior .alpha .directory
    next := none },
  { id := "successful_short_copy_keeps_the_previous_wheel"
    order := [.alpha, .gamma, .beta]
    copyChanges := [(.gamma, "copy".toUTF8.data.toList)]
    next := some { order := [.gamma] } },
  { id := "successful_same_size_copy_cannot_create_changed_wheel"
    archive := { platformAttempt with platform := .windows }
    order := [.alpha, .gamma, .beta]
    prior := update old .gamma .absent
    copyChanges := [(.gamma, "changed data.whl".toUTF8.data.toList)]
    next := some { order := [.gamma] } }
]

private def fileJson : File → Json
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .directory => Json.mkObj [("kind", .str "directory")]
  | .bytes data => Json.mkObj [("kind", .str "bytes"), ("data", toJson (data.map UInt8.toNat))]

private def filesJson (files : Files) (names := wheelNames) (filename : Wheel → String := name) : Json :=
  Json.mkObj (names.map fun wheel => (filename wheel, fileJson (files wheel)))

private def archiveJson : ReleasePackage.Output → Json
  | .absent => Json.mkObj [("kind", .str "absent")]
  | .previous => Json.mkObj [("kind", .str "previous")]
  | .directory => Json.mkObj [("kind", .str "directory")]
  | .archive format entries sealed _ => Json.mkObj [
    ("kind", .str (if format = .zip then "zip" else "tar.gz")),
    ("members", toJson entries.length), ("sealed", toJson sealed)]

private def copyIssue : CopyIssue → String
  | .sourceMissing => "missing_source" | .sourceDirectory => "source_directory"
  | .destinationDirectory => "destination_directory" | .interrupted => "transfer_error"
  | .contentChanged => "content_changed"

private def observationJson (result : CommandResult) (filename : Wheel → String := name) : Json :=
  let status := match result.archive.outcome with
    | .failed _ => "archive_failed"
    | .packaged => match result.wheels.issue with
      | none => "ok"
      | some (wheel, issue) => copyIssue issue ++ ":" ++ filename wheel
  Json.mkObj [("result", .str status), ("scanned", toJson (result.archive.outcome == .packaged)),
    ("archive", archiveJson result.archive.output), ("attempted", toJson (result.wheels.attempted.map filename)),
    ("wheel_outputs", filesJson result.wheels.files wheelNames filename)]

private def evaluate (fixture : Fixture) : CommandResult :=
  run fixture.archive fixture.order fixture.sources fixture.prior fixture.failAfter

private def Fixture.duringCopy (fixture : Fixture) : Files := fun wheel =>
  match fixture.copyChanges.find? (·.1 == wheel) with
  | some (_, data) => .bytes data
  | none => fixture.sources wheel

private def evaluateStagedCopy (fixture : Fixture) : CommandResult :=
  runVerified fixture.archive fixture.order fixture.sources fixture.duringCopy fixture.prior fixture.failAfter

private def retryArchive (fixture : Fixture) (next : NextAttempt) : ReleasePackage.Attempt :=
  let archive := { (ReleasePackage.defaultAttempt fixture.archive.platform) with
    versionOK := fixture.archive.versionOK
    binary := if next.hasBinary then .present else .missing }
  if next.hasLicense then archive else ReleasePackage.withSource archive .license .missing

private def evaluateRetry (fixture : Fixture) (previous : CommandResult) (next : NextAttempt) : CommandResult :=
  retry previous (retryArchive fixture next) next.order next.sources next.failAfter

private def faultsJson (order : List Wheel) (failAfter : Wheel → Option Nat) (filename : Wheel → String) : Json :=
  Json.mkObj (order.filterMap fun wheel => (failAfter wheel).map fun n => (filename wheel, toJson n))

private def assemblyJson : ReleaseStagedAssembly.Result → Json
  | .skipped => Json.mkObj [("kind", .str "skipped")]
  | .rejectedInventory (.wrongWheelCount platform) =>
    Json.mkObj [("kind", .str "wheel_count"), ("platform", .str (ReleaseAdmission.platformName platform))]
  | .rejectedInventory _ => Json.mkObj [("kind", .str "inventory")]
  | .unreadableWheel name => Json.mkObj [("kind", .str "wheel_io"), ("name", .str name)]
  | .rejectedAssembly .invalidReport => Json.mkObj [("kind", .str "report_binding")]
  | .rejectedAssembly .unreadableHash => Json.mkObj [("kind", .str "empty_asset")]
  | .rejectedAssembly _ => Json.mkObj [("kind", .str "assembly")]
  | .manifest names => Json.mkObj [("kind", .str "manifest"), ("names", toJson names)]

private def fixtureJson (fixture : Fixture) : Json :=
  let archive := fixture.archive
  let previous := evaluateStagedCopy fixture
  let filename := if fixture.binding.isSome then releaseName else name
  let retried := fixture.next.map fun next =>
    retryStaged previous (retryArchive fixture next) next.order next.sources next.failAfter
  let checks := match fixture.binding with
    | none => []
    | some binding => [("validation", Json.mkObj [("name", .str binding.name),
      ("payload", toJson (binding.payload.map UInt8.toNat)),
      ("expected", assemblyJson (ReleaseStagedAssembly.checksums "1.2.3" filename (retried.getD previous) binding))])]
  let stagedChecks := if fixture.checkStagedCopy.isSome then
    let attempted := evaluateStagedCopy fixture
    let repeated := evaluateStagedCopy { fixture with
      archive := { fixture.archive with output := attempted.archive.output }
      prior := attempted.wheels.files, failAfter := fun _ => none }
    [("staged_copy", Json.mkObj [("expected", observationJson attempted filename),
      ("retry_expected", observationJson repeated filename)])]
    else []
  Json.mkObj ([("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("archive", Json.mkObj [("platform", .str (if archive.platform = .windows then "windows-x86_64" else "linux-x86_64")),
      ("valid_version", toJson archive.versionOK), ("has_license", toJson (archive.inputs .license != .missing)),
      ("close_ok", toJson archive.closeOK), ("prior", archiveJson archive.output)]),
    ("wheel_directory", toJson fixture.wheelDirectory), ("order", toJson (fixture.order.map filename)),
    ("sources", filesJson fixture.sources fixture.order filename), ("prior_wheels", filesJson fixture.prior wheelNames filename),
    ("fail_after", faultsJson fixture.order fixture.failAfter filename), ("expected", observationJson previous filename)] ++
    (match fixture.next with
    | none => []
    | some next => [("retry", Json.mkObj [("order", toJson (next.order.map filename)),
      ("sources", filesJson next.sources next.order filename), ("fail_after", faultsJson next.order next.failAfter filename),
      ("has_binary", toJson next.hasBinary), ("has_license", toJson next.hasLicense),
      ("expected", observationJson (retried.getD previous) filename)])]) ++ checks ++ stagedChecks ++
    (if fixture.copyChanges.isEmpty then [] else [("copy_changes",
      Json.mkObj (fixture.copyChanges.map fun (wheel, data) => (filename wheel, toJson (data.map UInt8.toNat))))]))

private def openSource := "expected wheel".toUTF8.data.toList
private def openPrior := "previous wheel".toUTF8.data.toList
private def openPeer := "unrelated bytes".toUTF8.data.toList
private def openRetry := "retry wheel".toUTF8.data.toList

private def normalOpen : WheelOpenPlan := ⟨.bytes openSource, .bytes openSource, false, none⟩

private def openCases : List (String × WheelOpenPlan) := [
  ("probe_source", { normalOpen with fingerprint := .fifo }),
  ("copy_source", { normalOpen with source := .fifo }),
  ("readback", { normalOpen with readback := some .fifo }),
  ("occupied_candidate", { normalOpen with occupiedDraft := true })
]

private def openOutcomeName : WheelOpenOutcome → String
  | .installed => "installed"
  | .nonRegular => "nonregular"
  | .occupiedDraft => "occupied_candidate"
  | .transferFailed _ => "transfer_failed"
  | .waitingForWriter => "waiting_for_writer"

private def openObservationJson (result : WheelOpenResult) : Json :=
  Json.mkObj [("result", .str (openOutcomeName result.outcome)), ("published", fileJson result.published),
    ("peer", toJson (result.peer.map UInt8.toNat))]

private def openFixtureJson (event : String) (plan : WheelOpenPlan) : Json :=
  let refused := guardedWheelTransfer plan (.bytes openPrior) openPeer
  let retry := guardedWheelTransfer ⟨.bytes openRetry, .bytes openRetry, false, none⟩ refused.published refused.peer
  Json.mkObj [("schema", toJson (1 : Nat)), ("id", .str s!"wheel_open_{event}"), ("wheel_open", .str event),
    ("source", toJson (openSource.map UInt8.toNat)), ("prior", toJson (openPrior.map UInt8.toNat)),
    ("peer", toJson (openPeer.map UInt8.toNat)), ("retry_source", toJson (openRetry.map UInt8.toNat)),
    ("after_failure", openObservationJson refused), ("after_retry", openObservationJson retry)]

private def corpus := String.join ((fixtures.map fixtureJson ++
  openCases.map (fun (event, plan) => openFixtureJson event plan)).map fun row => Json.compress row ++ "\n")

private def variants : List (String × (Fixture → CommandResult)) := [
  ("stage_wheels_after_archive_failure", fun fixture =>
    { (evaluate fixture) with wheels := stage fixture.sources fixture.failAfter fixture.order fixture.prior }),
  ("reverse_glob_order", fun fixture => evaluate { fixture with order := fixture.order.reverse }),
  ("rollback_failed_wheel", fun fixture =>
    let actual := evaluate fixture
    match actual.wheels.issue with
    | some (wheel, _) =>
      { actual with wheels := { actual.wheels with files := update actual.wheels.files wheel (fixture.prior wheel) } }
    | none => actual),
  ("continue_after_wheel_failure", fun fixture =>
    let actual := evaluate fixture
    match actual.wheels.issue with
    | some _ =>
      let pending := fixture.order.drop actual.wheels.attempted.length
      let continued := stage fixture.sources fixture.failAfter pending actual.wheels.files
      { actual with wheels := { actual.wheels with files := continued.files } }
    | none => actual)
]

private def retryVariants : List (String × (Fixture → CommandResult → NextAttempt → CommandResult)) := [
  ("resume_after_previous_successful_copies", fun fixture previous next =>
    evaluateRetry fixture previous { next with
      order := next.order.filter fun wheel => !previous.wheels.completed.contains wheel }),
  ("reset_wheel_destinations_before_retry", fun fixture previous next =>
    evaluateRetry fixture { previous with wheels := { previous.wheels with files := fixture.prior } } next),
  ("clear_retry_destination_before_opening_missing_source", fun fixture previous next =>
    let files wheel := if next.order.contains wheel && next.sources wheel == .absent then File.absent
      else previous.wheels.files wheel
    evaluateRetry fixture { previous with wheels := { previous.wheels with files := files } } next)
]

private def assemblyVariants : List (String × (CommandResult → ReleaseStagedAssembly.Binding → ReleaseStagedAssembly.Result)) := [
  ("validate_only_wheels_copied_by_last_attempt", fun packaged binding =>
    let files wheel := if packaged.wheels.completed.contains wheel then packaged.wheels.files wheel else File.absent
    ReleaseStagedAssembly.checksums "1.2.3" releaseName
      { packaged with wheels := { packaged.wheels with files := files } } binding),
  ("trust_staged_wheel_without_checking_report_binding", fun packaged binding =>
    let replacement := match packaged.wheels.files .alpha with
      | .bytes payload => { name := releaseName .alpha, payload := payload : ReleaseStagedAssembly.Binding }
      | _ => binding
    ReleaseStagedAssembly.checksums "1.2.3" releaseName packaged replacement)
]

private def firstWheel := (List.replicate 64 (1 : UInt8))
private def retryWheel := File.bytes (List.replicate 64 2)
private def priorWheel := File.bytes (List.replicate 64 0)

private def recoveryCuts : List (String × ExitPoint) :=
  [("during-copy", .duringCopy 17), ("before-replace", .beforeReplace), ("after-replace", .afterReplace)]

private def recoveryStateJson (state : RecoveryState) : Json :=
  let published := if state.published = retryWheel then "retry"
    else if state.published = priorWheel then "prior" else "first"
  let draft := match state.stage with
    | .draft (.bytes bytes) => Json.mkObj (("kind", .str "draft") ::
        if bytes = firstWheel then [("complete", toJson true)]
        else [("complete", toJson false), ("count", toJson bytes.length)])
    | .draft _ => Json.mkObj [("kind", .str "invalid")]
    | .marked => Json.mkObj [("kind", .str "marked")]
    | .absent => Json.mkObj [("kind", .str "absent")]
  Json.mkObj [("published", .str published), ("stage", draft)]

private def recoveryCorpus := String.join (recoveryCuts.flatMap fun (label, cut) =>
  [false, true].map fun selected =>
  let stopped := exitWheel priorWheel firstWheel cut
  let retry := recoverWheel stopped (if selected then some retryWheel else none)
  let input := match cut with
    | .duringCopy count => [("copy_count", toJson count)]
    | _ => []
  (Json.mkObj ([("schema", toJson (1 : Nat)),
    ("id", .str s!"{label}-{if selected then "rebuilt" else "dropped"}"),
    ("cut", .str label), ("retry_selected", toJson selected),
    ("after_exit", recoveryStateJson stopped), ("after_retry", recoveryStateJson retry)] ++ input)).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release wheel staging corpus: {path}"
    return 1
  | ["--output-recovery", path] =>
    IO.FS.writeFile path recoveryCorpus
    return 0
  | ["--check-recovery", path] =>
    if (← IO.FS.readFile path) == recoveryCorpus then return 0
    IO.eprintln s!"stale release wheel recovery corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (event, plan) in openCases do
      let safe := guardedWheelTransfer plan (.bytes openPrior) openPeer
      let faulted := if plan.occupiedDraft then
          guardedWheelTransfer plan (.bytes openPrior) openPeer (exclusiveDraft := false)
        else guardedWheelTransfer plan (.bytes openPrior) openPeer (nonblocking := false)
      if safe == faulted then
        IO.eprintln s!"missed unsafe wheel open variant: {event}"
        return 2
      IO.println s!"unsafe_wheel_open: {event}"
    let mut stagedWitnesses := 0
    for fixture in fixtures do
      if let some kind := fixture.checkStagedCopy then
        let same := observationJson (evaluate fixture) == observationJson (evaluateStagedCopy fixture)
        match kind with
        | .matchesDirect =>
          unless same do
            IO.eprintln s!"staged and direct copy should agree: {fixture.id}"
            return 2
        | .differsFromDirect =>
          if same then
            IO.eprintln s!"staged copy replay failed to detect direct copy: {fixture.id}"
            return 2
          stagedWitnesses := stagedWitnesses + 1
    if stagedWitnesses == 0 then
      IO.eprintln "missing staged copy witnesses"
      return 2
    IO.println s!"direct_copy_instead_of_staged_copy: {stagedWitnesses} witnesses"
    for fixture in fixtures.filter (!·.copyChanges.isEmpty) do
      let accepted := runStaged fixture.archive fixture.order fixture.duringCopy fixture.prior fixture.failAfter
      if observationJson accepted == observationJson (evaluateStagedCopy fixture) then
        IO.eprintln s!"missed changed copy: {fixture.id}"
        return 2
      IO.println s!"trust_successful_copy: {fixture.id}"
    for (label, mutant) in variants do
      if let some fixture := fixtures.find? (fun f => observationJson (mutant f) != observationJson (evaluate f)) then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed release wheel staging variant: {label}"
        return 2
    for (label, mutant) in retryVariants do
      let differs (fixture : Fixture) := match fixture.next with
        | none => false
        | some next =>
          let previous := evaluate fixture
          observationJson (mutant fixture previous next) != observationJson (evaluateRetry fixture previous next)
      if let some fixture := fixtures.find? differs then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed release wheel retry variant: {label}"
        return 2
    for (label, mutant) in assemblyVariants do
      let differs (fixture : Fixture) := match fixture.binding with
        | none => false
        | some binding =>
          let previous := evaluate fixture
          let current := (fixture.next.map fun next => evaluateRetry fixture previous next).getD previous
          mutant current binding != ReleaseStagedAssembly.checksums "1.2.3" releaseName current binding
      if let some fixture := fixtures.find? differs then
        IO.println s!"{label}: {fixture.id}"
      else
        IO.eprintln s!"missed release wheel assembly variant: {label}"
        return 2
    let some (label, _) := recoveryCuts.find? (fun (_, cut) =>
      let stopped := exitWheel priorWheel firstWheel cut
      stopped != recoverWheel stopped none) | do
      IO.eprintln "missed release wheel recovery variant: skip_reclaim_when_no_wheel_selected"
      return 2
    IO.println s!"skip_reclaim_when_no_wheel_selected: {label}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_wheel_stage --output PATH | --check PATH | --output-recovery PATH | --check-recovery PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseWheelStageAuditMain

def main := ReleaseOracle.Cli.ReleaseWheelStageAuditMain.main
