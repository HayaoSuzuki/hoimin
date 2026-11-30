namespace HoiminOracle.ReduceFinalArtifactStaging

def canCommit (cutoff observedAt : Nat) (staged stopped : Bool) : Bool :=
  staged && !stopped && decide (observedAt < cutoff)

def canWriteAtCheckpoint (cutoff observedAt : Nat) (waiterAttached : Bool) : Bool :=
  waiterAttached && decide (observedAt < cutoff)

theorem a_dropped_waiter_precludes_writing_at_the_next_checkpoint (cutoff observedAt : Nat) :
    canWriteAtCheckpoint cutoff observedAt false = false := rfl

def exitCode (prior publicationStop : Option Nat) : Option Nat :=
  prior.or publicationStop

theorem deadline_precludes_commit (cutoff observedAt : Nat) (staged stopped : Bool)
    (expired : cutoff ≤ observedAt) : canCommit cutoff observedAt staged stopped = false := by
  simp [canCommit, Nat.not_lt.mpr expired]

theorem a_stop_precludes_commit_after_the_writer_returns (cutoff observedAt : Nat) (staged : Bool) :
    canCommit cutoff observedAt staged true = false := by
  simp [canCommit]

theorem published_artifact_requires_a_timely_stage (cutoff observedAt : Nat) (staged stopped : Bool)
    (published : canCommit cutoff observedAt staged stopped = true) :
    staged = true ∧ stopped = false ∧ observedAt < cutoff := by
  simpa [canCommit, and_assoc] using published

theorem a_delayed_publication_never_replaces_the_prior_stop (prior : Nat) (later : Option Nat) :
    exitCode (some prior) later = some prior := rfl

end HoiminOracle.ReduceFinalArtifactStaging
