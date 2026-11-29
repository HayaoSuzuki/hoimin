namespace HoiminOracle.ReduceOutputPublication

inductive File
  | absent | existing | written
  deriving DecidableEq, BEq

inductive Stop
  | admission | conflict | postcheck | spoolCleanup | deadline | interrupted
  deriving DecidableEq

structure Outcome where
  destination : File
  spool : Bool := true
  recorded : Bool := false
  stop : Option Stop := none
  deriving DecidableEq

/-- The destination is written exclusively and rollback can remove the owned copy. -/
def publish (existing admitted measured removed : Bool) : Outcome :=
  if !admitted then
    { destination := if existing then .existing else .absent, stop := some .admission }
  else if existing then
    { destination := .existing, stop := some .conflict }
  else if !measured then
    { destination := .absent, stop := some .postcheck }
  else if !removed then
    { destination := .written, recorded := true, stop := some .spoolCleanup }
  else
    { destination := .written, recorded := true, spool := false }

theorem every_retained_copy_is_recorded (existing admitted measured removed : Bool) :
    ((publish existing admitted measured removed).destination == File.written) =
    (publish existing admitted measured removed).recorded := by
  cases existing <;> cases admitted <;> cases measured <;> cases removed <;> decide

theorem preserves_existing_destination (admitted measured removed : Bool) :
    (publish true admitted measured removed).destination = .existing := by
  cases admitted <;> rfl

theorem rejected_copy_keeps_spool (removed : Bool) :
    publish false true false removed = { destination := .absent, stop := some .postcheck } := rfl

theorem unlink_failure_keeps_verified_evidence :
    publish false true true false =
      { destination := .written, recorded := true, stop := some .spoolCleanup } := rfl

inductive SampleStage
  | admission (existing : Bool)
  | postcopy

def stopSampling (stage : SampleStage) (reason : Stop) : Outcome :=
  { destination := match stage with
      | .admission true => .existing
      | _ => .absent,
    stop := some reason }

theorem stopped_sample_does_not_publish (stage : SampleStage) (reason : Stop) :
    (stopSampling stage reason).recorded = false ∧
      (stopSampling stage reason).spool = true ∧
      (stopSampling stage reason).stop = some reason := by
  cases stage <;> simp [stopSampling]

theorem stopped_postcopy_removes_unverified_destination (reason : Stop) :
    (stopSampling .postcopy reason).destination = .absent := rfl

theorem stop_before_admission_preserves_existing_destination (reason : Stop) :
    (stopSampling (.admission true) reason).destination = .existing := rfl

structure Staging where
  destination : File
  complete : Bool

def verifyAndPublish (staging : Staging) (passed : Bool) : File :=
  if staging.complete && passed && decide (staging.destination = .absent) then .written
  else staging.destination

theorem final_name_requires_a_complete_verified_copy (staging : Staging) (passed : Bool)
    (unpublished : staging.destination ≠ .written)
    (published : verifyAndPublish staging passed = .written) :
    staging.complete = true ∧ passed = true ∧ staging.destination = .absent := by
  cases staging with
  | mk destination complete =>
      cases destination <;> cases complete <;> cases passed <;>
        simp_all [verifyAndPublish]

theorem failed_copy_keeps_the_final_name_absent (passed : Bool) :
    verifyAndPublish ⟨.absent, false⟩ passed = .absent := rfl

theorem a_destination_created_before_publication_is_preserved (passed complete : Bool) :
    verifyAndPublish ⟨.existing, complete⟩ passed = .existing := by
  cases passed <;> cases complete <;> rfl

private def keepRejected : Outcome := { destination := .written, stop := some .postcheck }
private def forgetEvidence : Outcome := { destination := .written, stop := some .spoolCleanup }

example : keepRejected ≠ publish false true false true := by decide
example : forgetEvidence ≠ publish false true true false := by decide
example : { destination := File.written, stop := some Stop.deadline } ≠
    stopSampling .postcopy .deadline := by decide

end HoiminOracle.ReduceOutputPublication
