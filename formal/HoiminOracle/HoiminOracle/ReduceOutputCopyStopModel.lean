namespace HoiminOracle.ReduceOutputCopyStop

inductive CopyState
  | copying
  | returned
  | joined
  deriving DecidableEq

def canPublishTrial (owner : CopyState) (stopped staged : Bool) : Bool :=
  decide (owner = .joined ∧ stopped = false ∧ staged = true)

def canFinalize (owner : CopyState) (staged : Bool) : Bool :=
  decide (owner = .joined ∧ staged = false)

def confirmedCleanupBy (cutoff : Nat) (cleanup : Option Nat) : Bool :=
  cleanup.any (fun completed => decide (completed ≤ cutoff))

theorem stop_precludes_publication_even_after_the_copy_returns
    (owner : CopyState) (staged : Bool) :
    canPublishTrial owner true staged = false := by
  simp [canPublishTrial]

theorem finalization_requires_both_join_and_discard (owner : CopyState) (staged : Bool)
    (authorized : canFinalize owner staged = true) :
    owner = .joined ∧ staged = false := by
  simpa [canFinalize] using authorized

theorem late_discard_cannot_authorize_cleanup_within_grace (cutoff completed : Nat)
    (late : cutoff < completed) : confirmedCleanupBy cutoff (some completed) = false := by
  simp [confirmedCleanupBy, Nat.not_le.mpr late]

example : canFinalize .returned false = false := by decide
example : canFinalize .joined true = false := by decide

end HoiminOracle.ReduceOutputCopyStop
