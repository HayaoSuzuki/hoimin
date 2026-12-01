namespace HoiminOracle.ReduceFinalArtifactStaging

def canCommit (cutoff observedAt : Nat) (staged stopped : Bool) : Bool :=
  staged && !stopped && decide (observedAt < cutoff)

def canWriteAtCheckpoint (cutoff observedAt : Nat) (waiterAttached : Bool) : Bool :=
  waiterAttached && decide (observedAt < cutoff)

theorem a_dropped_waiter_precludes_writing_at_the_next_checkpoint (cutoff observedAt : Nat) :
    canWriteAtCheckpoint cutoff observedAt false = false := rfl

inductive Phase
  | writing | measuring | returned | accepted | discarded
  deriving DecidableEq

def finishMeasurement (phase : Phase) (fits : Bool) : Phase :=
  if phase = .measuring then (if fits then .returned else .discarded) else phase

def consumeReceipt (phase : Phase) (cutoff observedAt : Nat)
    (stopped waiterAttached : Bool) : Phase :=
  if phase = .returned then
    (if canCommit cutoff observedAt waiterAttached stopped then .accepted else .discarded)
  else phase

theorem a_successful_measurement_can_return_a_receipt_after_the_wait_is_dropped
    (cutoff observedAt : Nat) (stopped : Bool) :
    finishMeasurement .measuring true = .returned ∧
      consumeReceipt (finishMeasurement .measuring true) cutoff observedAt stopped false =
        .discarded := by
  simp [finishMeasurement, consumeReceipt, canCommit]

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

inductive ReceiptDestination where
  | publisher
  | blockingCleanup
  deriving DecidableEq

def routeReceipt (phase : Phase) (cutoff observedAt : Nat)
    (stopped waiterAttached runtimeLive : Bool) : Option ReceiptDestination :=
  if phase = .returned then
    if waiterAttached && !runtimeLive then none
    else if canCommit cutoff observedAt waiterAttached stopped then some .publisher
    else some .blockingCleanup
  else none

theorem teardown_routes_an_abandoned_returned_receipt_to_blocking_cleanup
    (cutoff observedAt : Nat) (stopped : Bool) :
    routeReceipt .returned cutoff observedAt stopped false false =
      some .blockingCleanup := rfl

theorem teardown_leaves_a_retained_receipt_unconsumed
    (cutoff observedAt : Nat) (stopped : Bool) :
    routeReceipt .returned cutoff observedAt stopped true false = none := rfl

theorem the_blocking_worker_keeps_an_abandoned_receipt_before_teardown
    (cutoff observedAt : Nat) (stopped runtimeLive : Bool) :
    routeReceipt .returned cutoff observedAt stopped false runtimeLive =
      some .blockingCleanup := by
  simp [routeReceipt, canCommit]

theorem publishing_a_returned_receipt_requires_the_live_runtime_and_admission
    (cutoff observedAt : Nat) (stopped waiterAttached runtimeLive : Bool)
    (published : routeReceipt .returned cutoff observedAt stopped waiterAttached runtimeLive =
      some .publisher) :
    runtimeLive = true ∧ waiterAttached = true ∧ stopped = false ∧ observedAt < cutoff := by
  cases runtimeLive <;> cases waiterAttached <;>
    simp [routeReceipt, canCommit] at published ⊢ <;> exact published

end HoiminOracle.ReduceFinalArtifactStaging

namespace HoiminOracle.ReduceStagingConfirmation

inductive Work
  | staging | settling | confirmed | unresolved
  deriving DecidableEq

inductive Completion
  | cleanReceipt | discardFailed | joinFailed

def observe (work : Work) (completion : Option Completion) : Work :=
  match work with
  | .staging | .settling =>
    match completion with
    | none => work
    | some .cleanReceipt => .confirmed
    | some .discardFailed | some .joinFailed => .unresolved
  | .confirmed | .unresolved => work

def mayAdvance (work : Work) : Bool := decide (work = .confirmed)

theorem absent_receipt_blocks_report_and_reclamation :
    mayAdvance (observe .staging (some .joinFailed)) = false := rfl

theorem a_terminal_settlement_failure_stays_unresolved (later : Option Completion) :
    observe (observe .settling (some .joinFailed)) later = .unresolved := rfl

theorem an_expired_wait_leaves_the_handle_joinable :
    observe .settling none = .settling ∧
      observe (observe .settling none) (some .cleanReceipt) = .confirmed := by
  exact ⟨rfl, rfl⟩

theorem failed_discard_blocks_report_and_reclamation :
    mayAdvance (observe .staging (some .discardFailed)) = false := rfl

end HoiminOracle.ReduceStagingConfirmation
