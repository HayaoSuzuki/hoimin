namespace HoiminOracle.ReduceOutputDirectory

inductive Entry
  | absent | owned | foreign
  deriving DecidableEq

inductive Stop
  | deadline | interrupt | abandoned
  deriving DecidableEq

structure Publication where
  entry : Entry
  created : Bool
  authority : Entry
  deriving DecidableEq

def publish (ready : Bool) (stopped : Option Stop) (destination : Entry) : Publication :=
  if ready = true ∧ stopped = none ∧ destination = .absent then ⟨.owned, true, .owned⟩
  else ⟨destination, false, .absent⟩

def replace (publication : Publication) (entry : Entry) : Publication :=
  { publication with entry }

def writeTarget (publication : Publication) : Entry := publication.authority

theorem stop_prevents_publication (ready : Bool) (stop : Stop) (destination : Entry) :
    publish ready (some stop) destination = ⟨destination, false, .absent⟩ := by
  simp [publish]

theorem collision_preserves_destination (ready : Bool) (stop : Option Stop)
    (destination : Entry) (occupied : destination ≠ .absent) :
    publish ready stop destination = ⟨destination, false, .absent⟩ := by
  simp [publish, occupied]

theorem publication_requires_readiness_and_empty_destination
    (ready : Bool) (stop : Option Stop) (entry : Entry) :
    (publish ready stop entry).created = true ↔
      ready = true ∧ stop = none ∧ entry = .absent := by
  cases ready <;> cases stop <;> cases entry <;> simp [publish] <;> decide

theorem replacement_does_not_redirect_writes (publication : Publication) (entry : Entry) :
    writeTarget (replace publication entry) = writeTarget publication := rfl

theorem publish_grants_only_owned_authority (ready : Bool) (stop : Option Stop)
    (entry : Entry) :
    writeTarget (publish ready stop entry) ≠ .foreign := by
  cases ready <;> cases stop <;> cases entry <;> simp [publish, writeTarget]

private def reopenTarget (publication : Publication) : Entry := publication.entry

example :
    let displaced := replace (publish true none .absent) .foreign
    reopenTarget displaced ≠ writeTarget displaced := by decide

inductive PreparationPhase where
  | queued
  | admitted
  | returned
  deriving DecidableEq

inductive DiscardOwner where
  | blockingWorker
  | formerWaiter
  deriving DecidableEq

/-- An admitted preparation or its successor retains any filesystem work.
    The cleanup worker for an unread result survives Tokio teardown. -/
def abandonPreparation (phase : PreparationPhase) : Option DiscardOwner :=
  match phase with
  | .queued => none
  | .admitted => some .blockingWorker
  | .returned => some .blockingWorker

theorem abandoning_queued_preparation_admits_no_owner :
    abandonPreparation .queued = none := rfl

theorem abandoned_admission_keeps_cleanup_on_a_blocking_worker :
    abandonPreparation .admitted = some .blockingWorker := rfl

theorem abandoned_returned_directory_is_discarded_off_thread :
    abandonPreparation .returned = some .blockingWorker := rfl

theorem no_abandoned_preparation_discards_on_the_waiter (phase : PreparationPhase) :
    abandonPreparation phase ≠ some .formerWaiter := by
  cases phase <;> decide

def expirePreparation (phase : PreparationPhase) (cutoff observedAt : Nat) :
    Option DiscardOwner :=
  if phase = .returned ∧ cutoff ≤ observedAt then some .blockingWorker else none

theorem parked_ready_cleanup_uses_the_worker (cutoff observedAt : Nat)
    (expired : cutoff ≤ observedAt) :
    expirePreparation .returned cutoff observedAt = some .blockingWorker := by
  simp [expirePreparation, expired]

theorem ready_expiry_waits_for_the_cutoff (cutoff observedAt : Nat)
    (beforeCutoff : observedAt < cutoff) :
    expirePreparation .returned cutoff observedAt = none := by
  simp [expirePreparation, Nat.not_le.mpr beforeCutoff]

end HoiminOracle.ReduceOutputDirectory
