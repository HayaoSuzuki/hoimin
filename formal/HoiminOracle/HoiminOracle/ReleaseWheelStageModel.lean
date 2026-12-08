import HoiminOracle.ReleasePackageModel

namespace HoiminOracle.ReleaseWheelStage

open ReleasePackage (Attempt Observation)

inductive Wheel | alpha | beta | gamma | spare
  deriving DecidableEq, Repr

inductive File | absent | directory | bytes (data : List UInt8)
  deriving DecidableEq, Repr

inductive CopyIssue | sourceMissing | sourceDirectory | destinationDirectory | interrupted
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

abbrev Files := Wheel → File

structure Stage where
  files : Files
  completed : List Wheel := []
  issue : Option (Wheel × CopyIssue) := none

def update (files : Files) (wheel : Wheel) (value : File) : Files :=
  fun name => if name = wheel then value else files name

/-- The list is the order yielded by the one-level wheel glob. Sources are
    observed at copy time, so a path in the list may already have disappeared. -/
def stage (sources : Files) (failAfter : Wheel → Option Nat) : List Wheel → Files → Stage
  | [], prior => { files := prior }
  | wheel :: rest, prior =>
    let result := copy (sources wheel) (prior wheel) (failAfter wheel)
    let next := update prior wheel result.file
    match result.issue with
    | some issue => { files := next, issue := some (wheel, issue) }
    | none =>
      let tail := stage sources failAfter rest next
      { tail with completed := wheel :: tail.completed }

def Stage.attempted (stage : Stage) : List Wheel :=
  stage.completed ++ (stage.issue.map (fun failure => [failure.1])).getD []

structure CommandResult where
  archive : Observation
  wheels : Stage

def run (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) : CommandResult :=
  let packaged := ReleasePackage.package archive
  match packaged.outcome with
  | .failed _ => ⟨packaged, { files := prior }⟩
  | .packaged => ⟨packaged, stage sources failAfter order prior⟩

theorem archive_failure_leaves_wheels (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) (issue : ReleasePackage.Issue)
    (failed : (ReleasePackage.package archive).outcome = .failed issue) :
    (run archive order sources prior failAfter).wheels = { files := prior } := by
  simp [run, failed]

theorem staging_preserves_archive_observation (archive : Attempt) (order : List Wheel) (sources prior : Files)
    (failAfter : Wheel → Option Nat) :
    (run archive order sources prior failAfter).archive = ReleasePackage.package archive := by
  cases status : (ReleasePackage.package archive).outcome <;> simp [run, status]

theorem attempts_form_prefix (sources prior : Files) (failAfter : Wheel → Option Nat) (order : List Wheel) :
    ∃ suffix, (stage sources failAfter order prior).attempted ++ suffix = order := by
  induction order generalizing prior with
  | nil => exact ⟨[], rfl⟩
  | cons wheel rest ih =>
    cases status : (copy (sources wheel) (prior wheel) (failAfter wheel)).issue with
    | some issue => exact ⟨rest, by simp [stage, Stage.attempted, status]⟩
    | none =>
      obtain ⟨suffix, kept⟩ := ih (update prior wheel (copy (sources wheel) (prior wheel) (failAfter wheel)).file)
      exact ⟨suffix, by simpa [stage, Stage.attempted, status] using congrArg (List.cons wheel) kept⟩

theorem successful_stage_copies_every_match (sources prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (success : (stage sources failAfter order prior).issue = none) :
    (stage sources failAfter order prior).completed = order := by
  induction order generalizing prior with
  | nil => rfl
  | cons wheel rest ih =>
    cases status : (copy (sources wheel) (prior wheel) (failAfter wheel)).issue with
    | some issue => simp [stage, status] at success
    | none =>
      have complete : (stage sources failAfter rest
          (update prior wheel (copy (sources wheel) (prior wheel) (failAfter wheel)).file)).issue = none := by
        simpa [stage, status] using success
      simp [stage, status, ih _ complete]

theorem unattempted_wheel_keeps_prior (sources prior : Files) (failAfter : Wheel → Option Nat)
    (order : List Wheel) (wheel : Wheel)
    (unattempted : wheel ∉ (stage sources failAfter order prior).attempted) :
    (stage sources failAfter order prior).files wheel = prior wheel := by
  induction order generalizing prior with
  | nil => rfl
  | cons first rest ih =>
    cases status : (copy (sources first) (prior first) (failAfter first)).issue with
    | some issue =>
      have distinct : wheel ≠ first := by simpa [stage, Stage.attempted, status] using unattempted
      simp [stage, status, update, distinct]
    | none =>
      have remaining : wheel ≠ first ∧ wheel ∉ (stage sources failAfter rest
          (update prior first (copy (sources first) (prior first) (failAfter first)).file)).attempted := by
        simpa [stage, Stage.attempted, status] using unattempted
      exact (by simpa [stage, status, update, remaining.1] using ih _ remaining.2)

theorem transfer_error_keeps_only_new_prefix (data old : List UInt8) (count : Nat) :
    copy (.bytes data) (.bytes old) (some count) = ⟨.bytes (data.take count), some .interrupted⟩ := rfl

end HoiminOracle.ReleaseWheelStage
