import HoiminOracle.ReduceShutdownCleanupModel

namespace HoiminOracle.ReduceRootCleanupIo

inductive RootEvidence
  | removed | retained | unconfirmed
  deriving DecidableEq

inductive Reading
  | outputOnly | includesRoot | refused
  deriving DecidableEq

def accept (cutoff : Nat) (finished : Option (Nat × Bool)) : RootEvidence :=
  match finished with
  | none => .unconfirmed
  | some (atTick, clean) =>
    if atTick < cutoff then (if clean then .removed else .retained) else .unconfirmed

def measure (evidence : RootEvidence) : Reading :=
  match evidence with
  | .removed => .outputOnly
  | .retained => .includesRoot
  | .unconfirmed => .refused

def acceptWhileWaiting (waiting : Bool) (cutoff : Nat) (finished : Option (Nat × Bool)) :
    RootEvidence :=
  if waiting then accept cutoff finished else .unconfirmed

theorem dropping_the_waiter_suppresses_even_a_timely_clean_result (cutoff atTick : Nat) :
    measure (acceptWhileWaiting false cutoff (some (atTick, true))) = .refused := rfl

theorem held_cleanup_suppresses_measurement (cutoff : Nat) :
    measure (accept cutoff none) = .refused := rfl

theorem late_cleanup_suppresses_measurement (cutoff atTick : Nat) (clean : Bool)
    (late : cutoff ≤ atTick) : measure (accept cutoff (some (atTick, clean))) = .refused := by
  simp [accept, measure, Nat.not_lt.mpr late]

theorem output_only_requires_accepted_removal (cutoff atTick : Nat) (clean : Bool) :
    measure (accept cutoff (some (atTick, clean))) = .outputOnly ↔
       atTick < cutoff ∧ clean = true := by
  by_cases timely : atTick < cutoff <;> cases clean <;> simp [accept, measure, timely]

def permitsRemoval (drain : ReduceShutdownCleanup.Drain) (monitorJoined marker : Bool)
    (cutoff atTick : Nat) : Bool :=
  marker && ReduceShutdownCleanup.removeChildren drain monitorJoined (decide (atTick < cutoff))

def permitsNextCleanupOperation (waiting : Bool) (drain : ReduceShutdownCleanup.Drain)
    (monitorJoined marker : Bool) (cutoff atTick : Nat) : Bool :=
  waiting && permitsRemoval drain monitorJoined marker cutoff atTick

theorem a_ready_marker_does_not_reopen_admission_after_waiter_drop
    (drain : ReduceShutdownCleanup.Drain) (monitorJoined : Bool) (cutoff atTick : Nat) :
    permitsNextCleanupOperation false drain monitorJoined true cutoff atTick = false := rfl

theorem ready_marker_after_cutoff_does_not_authorize_removal
    (drain : ReduceShutdownCleanup.Drain) (monitorJoined : Bool) (cutoff atTick : Nat)
    (late : cutoff ≤ atTick) : permitsRemoval drain monitorJoined true cutoff atTick = false := by
  simp [permitsRemoval, ReduceShutdownCleanup.removeChildren, Nat.not_lt.mpr late]

theorem removal_requires_marker_and_shutdown_authorization
    (drain : ReduceShutdownCleanup.Drain) (monitorJoined marker : Bool) (cutoff atTick : Nat)
    (permitted : permitsRemoval drain monitorJoined marker cutoff atTick = true) :
    marker = true ∧ ReduceShutdownCleanup.close drain monitorJoined = .authorized := by
  have both : marker = true ∧ ReduceShutdownCleanup.removeChildren drain monitorJoined
      (decide (atTick < cutoff)) = true := by
    simpa [permitsRemoval, Bool.and_eq_true] using permitted
  exact ⟨both.1, ((ReduceShutdownCleanup.child_removal_requires_all_evidence
    drain monitorJoined (decide (atTick < cutoff))).mp both.2).1⟩

example : Reading.includesRoot ≠ measure (accept 10 none) := by decide
example : Reading.outputOnly ≠ measure (accept 10 (some (10, true))) := by decide

end HoiminOracle.ReduceRootCleanupIo
