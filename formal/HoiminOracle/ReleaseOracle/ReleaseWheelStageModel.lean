import ReleaseOracle.ReleasePackageModel

namespace ReleaseOracle.ReleaseWheelStage

open ReleasePackage (Attempt Observation)

inductive Wheel | alpha | beta | gamma | spare
  deriving DecidableEq, Repr

inductive File | absent | directory | bytes (data : List UInt8)
  deriving DecidableEq, Repr

inductive CopyIssue | sourceMissing | sourceDirectory | destinationDirectory | interrupted | contentChanged
  deriving DecidableEq, Repr

structure CopyResult where
  file : File
  issue : Option CopyIssue
  deriving DecidableEq, Repr

/-- A copy that opens the destination has already truncated it when a transfer
    reports failure. The injected count includes bytes delivered before failure. -/
def copy (source destination : File) (failAfter : Option Nat) : CopyResult :=
  match source, destination with
  | .absent, _ => ⟨destination, some .sourceMissing⟩
  | .directory, _ => ⟨destination, some .sourceDirectory⟩
  | .bytes _, .directory => ⟨.directory, some .destinationDirectory⟩
  | .bytes data, _ => match failAfter with
    | none => ⟨.bytes data, none⟩
    | some written => ⟨.bytes (data.take written), some .interrupted⟩

/-- The completed draft must equal the observation made before copying.
    A copy receipt alone carries no evidence of byte equality. -/
def verifyCopy (approved destination : File) (transferred : CopyResult) : CopyResult :=
  match transferred.issue with
  | some issue => ⟨destination, some issue⟩
  | none =>
    if transferred.file ≠ approved then ⟨destination, some .contentChanged⟩
    else if destination = .directory then ⟨destination, some .destinationDirectory⟩
    else transferred

abbrev Files := Wheel → File

/-- The approved file is the pre-copy observation. A later read may see
    different bytes. Only a matching draft can replace the public file. -/
def verifyTransfer (duringCopy : Files) (wheel : Wheel) (approved destination : File)
    (failAfter : Option Nat) : CopyResult :=
  match approved with
  | .absent => ⟨destination, some .sourceMissing⟩
  | .directory => ⟨destination, some .sourceDirectory⟩
  | .bytes _ => verifyCopy approved destination (copy (duringCopy wheel) .absent failAfter)

inductive WheelInput | bytes (data : List UInt8) | fifo
  deriving DecidableEq, Repr

structure WheelOpenPlan where
  fingerprint : WheelInput
  source : WheelInput
  occupiedDraft : Bool := false
  readback : Option WheelInput := none
  deriving Repr

inductive WheelOpenOutcome
  | installed | nonRegular | occupiedDraft | transferFailed (issue : CopyIssue) | waitingForWriter
  deriving DecidableEq, Repr

structure WheelOpenResult where
  outcome : WheelOpenOutcome
  published : File
  peer : List UInt8
  deriving DecidableEq, Repr

/-- The occupied draft is a hard link to the peer. The readback normally
    observes the transferred bytes but can see a replacement. -/
def guardedWheelTransfer (plan : WheelOpenPlan) (prior : File) (peer : List UInt8)
    (nonblocking := true) (exclusiveDraft := true) : WheelOpenResult :=
  let rejected observedPeer : WheelOpenResult :=
    ⟨if nonblocking then .nonRegular else .waitingForWriter, prior, observedPeer⟩
  match plan.fingerprint, plan.source with
  | .fifo, _ | _, .fifo => rejected peer
  | .bytes approved, .bytes copied =>
    if plan.occupiedDraft && exclusiveDraft then ⟨.occupiedDraft, prior, peer⟩
    else
      let observedPeer := if plan.occupiedDraft then copied else peer
      match plan.readback.getD (.bytes copied) with
      | .fifo => rejected observedPeer
      | .bytes readback =>
        let result := verifyCopy (.bytes approved) prior ⟨.bytes readback, none⟩
        ⟨(result.issue.map .transferFailed).getD .installed, result.file, observedPeer⟩

theorem guarded_transfer_returns_and_preserves_peer (plan : WheelOpenPlan) (prior : File)
    (peer : List UInt8) :
    let result := guardedWheelTransfer plan prior peer
    result.outcome ≠ .waitingForWriter ∧ result.peer = peer := by
  rcases plan with ⟨fingerprint, source, occupied, readback⟩
  rcases readback with _ | (data | _) <;>
    cases fingerprint <;> cases source <;> cases occupied <;> cases prior <;>
    simp [guardedWheelTransfer, verifyCopy] <;> split <;> simp_all

theorem guarded_transfer_installs_approved_or_keeps_prior (plan : WheelOpenPlan) (prior : File)
    (peer : List UInt8) :
    let result := guardedWheelTransfer plan prior peer
    result.published =
      if result.outcome = .installed then
        match plan.fingerprint with
        | .bytes approved => .bytes approved
        | .fifo => prior
      else prior := by
  rcases plan with ⟨fingerprint, source, occupied, readback⟩
  rcases readback with _ | (data | _) <;>
    cases fingerprint <;> cases source <;> cases occupied <;> cases prior <;>
    simp [guardedWheelTransfer, verifyCopy] <;> split <;> simp_all

structure Stage where
  files : Files
  completed : List Wheel := []
  issue : Option (Wheel × CopyIssue) := none

def update (files : Files) (wheel : Wheel) (value : File) : Files :=
  fun name => if name = wheel then value else files name

/-- The list is the order yielded by the one-level wheel glob. Sources are
    observed at copy time, so a path in the list may already have disappeared. -/
def stageWith (copyFile : Wheel → File → File → Option Nat → CopyResult)
    (sources : Files) (failAfter : Wheel → Option Nat) : List Wheel → Files → Stage
  | [], prior => { files := prior }
  | wheel :: rest, prior =>
    let result := copyFile wheel (sources wheel) (prior wheel) (failAfter wheel)
    let next := update prior wheel result.file
    match result.issue with
    | some issue => { files := next, issue := some (wheel, issue) }
    | none =>
      let tail := stageWith copyFile sources failAfter rest next
      { tail with completed := wheel :: tail.completed }

abbrev stage := stageWith (fun _ => copy)

def Stage.attempted (stage : Stage) : List Wheel :=
  stage.completed ++ (stage.issue.map (fun failure => [failure.1])).getD []

structure CommandResult where
  archive : Observation
  wheels : Stage

/-- Packaging controls whether staging starts. A failure leaves all prior
    wheels untouched, and staging can never rewrite the archive result. -/
private def afterArchive (packaged : Observation) (prior : Files) (transfer : Files → Stage) :
    CommandResult :=
  ⟨packaged, match packaged.outcome with
    | .failed _ => { files := prior }
    | .packaged => transfer prior⟩

/-- Direct copying models the earlier behavior where a failure can leave a prefix. -/
def run (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) : CommandResult :=
  afterArchive (ReleasePackage.package archive) prior (stage sources failAfter order)

/-- A staged release publishes each verified wheel in glob order. The two
    source views let a caller model replacement during the transfer. -/
def runVerified (archive : Attempt) (order : List Wheel) (sources duringCopy prior : Files)
    (failAfter : Wheel → Option Nat) : CommandResult :=
  afterArchive (ReleasePackage.stagedPackage archive) prior
    (stageWith (verifyTransfer duringCopy) sources failAfter order)

def runStaged (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) : CommandResult :=
  runVerified archive order sources sources prior failAfter

/-- A repeat of the CLI starts with the bytes left by the prior call and an
    independently enumerated input list. There is no cursor to resume. -/
def retry (previous : CommandResult) (archive : Attempt) (order : List Wheel) (sources : Files)
    (failAfter : Wheel → Option Nat) : CommandResult :=
  run { archive with output := previous.archive.output } order sources previous.wheels.files failAfter

def retryStaged (previous : CommandResult) (archive : Attempt) (order : List Wheel)
    (sources : Files) (failAfter : Wheel → Option Nat) : CommandResult :=
  runStaged { archive with output := previous.archive.output } order sources previous.wheels.files failAfter

inductive ExitPoint | duringCopy (count : Nat) | beforeReplace | afterReplace
  deriving DecidableEq, Repr

inductive RecoveryStage | absent | marked | draft (file : File)
  deriving DecidableEq, Repr

structure RecoveryState where
  published : File
  stage : RecoveryStage
  deriving DecidableEq, Repr

/-- The lock is released when the process exits. The after-replace cut
    presumes that the replacement succeeded. -/
def exitWheel (prior : File) (source : List UInt8) (cut : ExitPoint) : RecoveryState :=
  match cut with
  | .duringCopy count => ⟨prior, .draft (.bytes (source.take count))⟩
  | .beforeReplace => ⟨prior, .draft (.bytes source)⟩
  | .afterReplace => ⟨.bytes source, .marked⟩

/-- After the archive succeeds, wheel staging reclaims its owned draft even
    when this enumeration selects no wheel. A selected source is copied afresh. -/
def recoverWheel (stopped : RecoveryState) (selected : Option File) : RecoveryState :=
  let published := match selected with
    | some source => (verifyTransfer (fun _ => source) .alpha source stopped.published none).file
    | none => stopped.published
  ⟨published, .absent⟩

theorem exit_before_replace_keeps_public_wheel (prior : File) (source : List UInt8)
    (cut : ExitPoint) (notReplaced : cut ≠ .afterReplace) :
    (exitWheel prior source cut).published = prior := by
  cases cut <;> simp_all [exitWheel]

theorem retry_without_selection_clears_only_the_stage (stopped : RecoveryState) :
    recoverWheel stopped none = ⟨stopped.published, .absent⟩ := rfl

theorem retry_copies_fresh_bytes (stopped : RecoveryState) (fresh : List UInt8)
    (regularDestination : stopped.published ≠ .directory) :
    recoverWheel stopped (some (.bytes fresh)) = ⟨.bytes fresh, .absent⟩ := by
  simp [recoverWheel, verifyTransfer, copy, verifyCopy, regularDestination]

theorem archive_failure_leaves_wheels (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) (issue : ReleasePackage.Issue)
    (failed : (ReleasePackage.package archive).outcome = .failed issue) :
    (run archive order sources prior failAfter).wheels = { files := prior } := by
  simp [run, afterArchive, failed]

theorem staged_archive_failure_preserves_outputs (archive : Attempt) (order : List Wheel)
    (sources prior : Files) (failAfter : Wheel → Option Nat) (issue : ReleasePackage.Issue)
    (failed : (ReleasePackage.stagedPackage archive).outcome = .failed issue) :
    (runStaged archive order sources prior failAfter).archive.output = archive.output ∧
      (runStaged archive order sources prior failAfter).wheels = { files := prior } := by
  have preserved : (ReleasePackage.stagedPackage archive).output = archive.output :=
    ReleasePackage.install_failure_preserves_output _ _ _ _ issue failed
  simp [runStaged, runVerified, afterArchive, failed, preserved]

theorem staging_preserves_archive_observation (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) :
    (run archive order sources prior failAfter).archive = ReleasePackage.package archive := rfl

theorem attempts_form_prefix (sources prior : Files) (failAfter : Wheel → Option Nat) (order : List Wheel) :
    ∃ suffix, (stage sources failAfter order prior).attempted ++ suffix = order := by
  induction order generalizing prior with
  | nil => exact ⟨[], rfl⟩
  | cons wheel rest ih =>
    cases status : (copy (sources wheel) (prior wheel) (failAfter wheel)).issue with
    | some issue => exact ⟨rest, by simp [stage, stageWith, Stage.attempted, status]⟩
    | none =>
      obtain ⟨suffix, kept⟩ := ih (update prior wheel (copy (sources wheel) (prior wheel) (failAfter wheel)).file)
      exact ⟨suffix, by simpa [stage, stageWith, Stage.attempted, status] using congrArg (List.cons wheel) kept⟩

theorem successful_stage_copies_every_match (sources prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (success : (stage sources failAfter order prior).issue = none) :
    (stage sources failAfter order prior).completed = order := by
  induction order generalizing prior with
  | nil => rfl
  | cons wheel rest ih =>
    cases status : (copy (sources wheel) (prior wheel) (failAfter wheel)).issue with
    | some issue => simp [stage, stageWith, status] at success
    | none =>
      have complete : (stage sources failAfter rest
          (update prior wheel (copy (sources wheel) (prior wheel) (failAfter wheel)).file)).issue = none := by
        simpa [stage, stageWith, status] using success
      simp [stage, stageWith, status, ih _ complete]

theorem unattempted_wheel_keeps_prior (sources prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (wheel : Wheel)
    (unattempted : wheel ∉ (stage sources failAfter order prior).attempted) :
    (stage sources failAfter order prior).files wheel = prior wheel := by
  induction order generalizing prior with
  | nil => rfl
  | cons first rest ih =>
    cases status : (copy (sources first) (prior first) (failAfter first)).issue with
    | some issue =>
      have distinct : wheel ≠ first := by simpa [stage, stageWith, Stage.attempted, status] using unattempted
      simp [stage, stageWith, status, update, distinct]
    | none =>
      have remaining : wheel ≠ first ∧ wheel ∉ (stage sources failAfter rest
          (update prior first (copy (sources first) (prior first) (failAfter first)).file)).attempted := by
        simpa [stage, stageWith, Stage.attempted, status] using unattempted
      exact (by simpa [stage, stageWith, status, update, remaining.1] using ih _ remaining.2)

theorem transfer_error_keeps_only_new_prefix (data old : List UInt8) (count : Nat) :
    copy (.bytes data) (.bytes old) (some count) = ⟨.bytes (data.take count), some .interrupted⟩ := rfl

theorem copied_file_equals_source (source prior : File) (failAfter : Option Nat)
    (success : (copy source prior failAfter).issue = none) : (copy source prior failAfter).file = source := by
  cases source <;> cases prior <;> cases failAfter <;> simp_all [copy]

theorem verified_copy_publishes_approved_bytes_or_keeps_prior
    (approved prior : File) (transferred : CopyResult) :
    let result := verifyCopy approved prior transferred
    result.file = if result.issue.isNone then approved else prior := by
  cases transferred with
  | mk contents issue =>
    cases issue with
    | some error => rfl
    | none =>
      by_cases same : contents = approved <;> by_cases directory : prior = .directory <;>
        simp [verifyCopy, same, directory]

theorem successful_transfer_with_changed_bytes_keeps_prior
    (approved prior candidate : File) (changed : candidate ≠ approved) :
    verifyCopy approved prior ⟨candidate, none⟩ = ⟨prior, some .contentChanged⟩ := by
  simp [verifyCopy, changed]

theorem verified_transfer_file (duringCopy : Files) (wheel : Wheel) (approved prior : File)
    (failAfter : Option Nat) :
    let result := verifyTransfer duringCopy wheel approved prior failAfter
    result.file = if result.issue.isNone then approved else prior := by
  cases approved with
  | absent => rfl
  | directory => rfl
  | bytes data =>
    exact verified_copy_publishes_approved_bytes_or_keeps_prior
      (.bytes data) prior (copy (duringCopy wheel) .absent failAfter)

theorem staged_files_equal_completed_sources (sources duringCopy prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (wheel : Wheel) :
    let result := stageWith (verifyTransfer duringCopy) sources failAfter order prior
    result.files wheel = if wheel ∈ result.completed then sources wheel else prior wheel := by
  induction order generalizing prior with
  | nil => simp [stageWith]
  | cons first rest ih =>
    have file := verified_transfer_file duringCopy first (sources first) (prior first) (failAfter first)
    cases status : (verifyTransfer duringCopy first (sources first) (prior first) (failAfter first)).issue with
    | some issue =>
      simp [status] at file
      by_cases same : wheel = first <;> simp [stageWith, status, file, update, same]
    | none =>
      simp [status] at file
      have tail := ih (update prior first (sources first))
      by_cases same : wheel = first
      · subst first
        simp [stageWith, status, file, tail, update]
      · simpa [stageWith, status, file, update, same] using tail

theorem staged_retry_preserves_every_uncompleted_wheel (previous : CommandResult) (archive : Attempt)
    (order : List Wheel) (sources : Files) (failAfter : Wheel → Option Nat) (wheel : Wheel)
    (incomplete : wheel ∉ (retryStaged previous archive order sources failAfter).wheels.completed) :
    (retryStaged previous archive order sources failAfter).wheels.files wheel = previous.wheels.files wheel := by
  cases status : (ReleasePackage.stagedPackage { archive with output := previous.archive.output }).outcome with
  | failed error => simp [retryStaged, runStaged, runVerified, afterArchive, status]
  | packaged =>
    simp [retryStaged, runStaged, runVerified, afterArchive, status] at incomplete ⊢
    simpa [incomplete] using staged_files_equal_completed_sources sources sources previous.wheels.files failAfter order wheel

theorem successful_stage_uses_current_source (sources prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (wheel : Wheel) (listed : wheel ∈ order)
    (success : (stage sources failAfter order prior).issue = none) :
    (stage sources failAfter order prior).files wheel = sources wheel := by
  induction order generalizing prior with
  | nil => simp at listed
  | cons first rest ih =>
    cases status : (copy (sources first) (prior first) (failAfter first)).issue with
    | some issue => simp [stage, stageWith, status] at success
    | none =>
      let next := update prior first (copy (sources first) (prior first) (failAfter first)).file
      have tailOK : (stage sources failAfter rest next).issue = none := by
        simpa [stage, stageWith, next, status] using success
      have evaluated : (stage sources failAfter (first :: rest) prior).files wheel =
          (stage sources failAfter rest next).files wheel := by
        simp [stage, stageWith, next, status]
      rw [evaluated]
      by_cases later : wheel ∈ rest
      · exact ih next later tailOK
      · have same : wheel = first := (List.mem_cons.mp listed).resolve_right later
        subst first
        have completed := successful_stage_copies_every_match sources next failAfter rest tailOK
        have unattempted : wheel ∉ (stage sources failAfter rest next).attempted := by
          simpa [Stage.attempted, completed, tailOK] using later
        rw [unattempted_wheel_keeps_prior _ _ _ _ _ unattempted]
        simpa [next, update] using copied_file_equals_source (sources wheel) (prior wheel) (failAfter wheel) status

theorem retry_keeps_unlisted_output (previous : CommandResult) (archive : Attempt) (order : List Wheel)
    (sources : Files) (failAfter : Wheel → Option Nat) (wheel : Wheel) (unlisted : wheel ∉ order) :
    (retry previous archive order sources failAfter).wheels.files wheel = previous.wheels.files wheel := by
  cases status : (ReleasePackage.package { archive with output := previous.archive.output }).outcome with
  | failed issue => simp [retry, run, afterArchive, status]
  | packaged =>
    obtain ⟨suffix, kept⟩ := attempts_form_prefix sources previous.wheels.files failAfter order
    have unattempted : wheel ∉ (stage sources failAfter order previous.wheels.files).attempted := by
      intro attempted
      exact unlisted (kept ▸ List.mem_append_left suffix attempted)
    simpa [retry, run, afterArchive, status] using unattempted_wheel_keeps_prior _ _ _ _ _ unattempted

theorem successful_retry_copies_current_input (previous : CommandResult) (archive : Attempt) (order : List Wheel)
    (sources : Files) (failAfter : Wheel → Option Nat) (wheel : Wheel) (listed : wheel ∈ order)
    (archiveOK : (retry previous archive order sources failAfter).archive.outcome = .packaged)
    (copiesOK : (retry previous archive order sources failAfter).wheels.issue = none) :
    (retry previous archive order sources failAfter).wheels.files wheel = sources wheel := by
  have status : (ReleasePackage.package { archive with output := previous.archive.output }).outcome =
      .packaged := archiveOK
  have success : (stage sources failAfter order previous.wheels.files).issue = none := by
    simpa [retry, run, afterArchive, status] using copiesOK
  simpa [retry, run, afterArchive, status] using successful_stage_uses_current_source _ _ _ _ _ listed success

theorem retry_preflight_failure_preserves_outputs (previous : CommandResult) (archive : Attempt) (order : List Wheel)
    (sources : Files) (failAfter : Wheel → Option Nat) (issue : ReleasePackage.Issue)
    (refused : ReleasePackage.preflight { archive with output := previous.archive.output } = .error issue) :
    let result := retry previous archive order sources failAfter
    result.archive.output = previous.archive.output ∧ result.wheels.files = previous.wheels.files := by
  simp [retry, run, afterArchive, ReleasePackage.package, refused]

end ReleaseOracle.ReleaseWheelStage
