namespace HoiminOracle.ProcessProbeCutoff

inductive Reply | absent | present | failed
  deriving DecidableEq

inductive Verdict | quiescent | unproven | error
  deriving DecidableEq

def classify : Reply → Verdict
  | .absent => .quiescent
  | .present => .unproven
  | .failed => .error

def admit (submitted started cutoff : Nat) : Prop :=
  submitted < cutoff ∧ started < cutoff

instance (submitted started cutoff : Nat) : Decidable (admit submitted started cutoff) :=
  inferInstanceAs (Decidable (submitted < cutoff ∧ started < cutoff))

def probe (submitted started observed cutoff : Nat) (reply : Reply) : Verdict :=
  if admit submitted started cutoff ∧ observed < cutoff then classify reply
  else .unproven

theorem expired_queue_leaves_absence_unproven (submitted started observed cutoff : Nat)
    (reply : Reply) (expired : cutoff ≤ started) :
    probe submitted started observed cutoff reply = .unproven := by
  simp [probe, admit, Nat.not_lt_of_ge expired]

theorem late_result_remains_unproven (submitted started observed cutoff : Nat) (reply : Reply)
    (expired : cutoff ≤ observed) :
    probe submitted started observed cutoff reply = .unproven := by
  simp [probe, Nat.not_lt_of_ge expired]

theorem absence_requires_timely_admission_and_observation (submitted started observed cutoff : Nat)
    (reply : Reply) (proven : probe submitted started observed cutoff reply = .quiescent) :
    admit submitted started cutoff ∧ observed < cutoff ∧ reply = .absent := by
  by_cases timely : admit submitted started cutoff ∧ observed < cutoff
  · cases reply <;> simp [probe, timely, classify] at proven
    exact ⟨timely.1, timely.2, rfl⟩
  · simp [probe, timely] at proven

theorem error_before_cutoff_is_retained (submitted started observed cutoff : Nat)
    (admitted : admit submitted started cutoff) (received : observed < cutoff) :
    probe submitted started observed cutoff .failed = .error := by
  simp [probe, admitted, received, classify]

inductive Ownership | queued | running | returned | disposing | released
  deriving DecidableEq

def takeWorker (started cutoff : Nat) : Ownership :=
  if started < cutoff then .running else .disposing

def expireWait : Ownership → Ownership
  | .returned => .disposing
  | other => other

def complete (waitExpired : Bool) : Ownership :=
  if waitExpired then .disposing else .returned

def finishDisposal : Ownership → Ownership
  | .disposing => .released
  | other => other

def canClose (owner : Ownership) : Bool :=
  decide (owner = .released)

theorem deadline_cannot_release_owner (owner : Ownership) :
    canClose (expireWait owner) = canClose owner := by
  cases owner <;> decide

theorem late_pickup_skips_the_probe_but_retains_ownership (started cutoff : Nat)
    (late : cutoff ≤ started) :
    takeWorker started cutoff = .disposing ∧ canClose (takeWorker started cutoff) = false := by
  simp [takeWorker, Nat.not_lt_of_ge late, canClose]

theorem running_probe_after_deadline_remains_owned_through_disposal :
    canClose (expireWait .running) = false ∧
    canClose (complete true) = false ∧
    canClose (finishDisposal (complete true)) = true := by decide

theorem only_disposal_can_release (owner : Ownership) (owned : canClose owner = false)
    (closed : canClose (finishDisposal owner) = true) : owner = .disposing := by
  cases owner <;> simp_all [canClose, finishDisposal]

end HoiminOracle.ProcessProbeCutoff
