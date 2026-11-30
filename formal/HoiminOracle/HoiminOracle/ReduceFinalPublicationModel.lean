namespace HoiminOracle.ReduceFinalPublication

inductive Receipt
  | missing | installed | installedAliasFailed | failed
  deriving DecidableEq

inductive Worker
  | queued | installing | installed | installedAliasFailed | failed
  deriving DecidableEq

def Worker.receipt : Worker → Receipt
  | .queued | .installing => .missing
  | .installed => .installed
  | .installedAliasFailed => .installedAliasFailed
  | .failed => .failed

inductive Outcome
  | confirmed | rejected | unconfirmed
  deriving DecidableEq

def classify (admitted : Bool) (receipt : Receipt) : Outcome :=
  match receipt with
  | .installed | .installedAliasFailed => .confirmed
  | .failed => .rejected
  | .missing => if admitted then .unconfirmed else .rejected

def observe (worker : Worker) (acceptsReceipt : Bool) : Outcome :=
  classify (decide (worker ≠ .queued)) (if acceptsReceipt then worker.receipt else .missing)

def mayRollback (ownsDiff : Bool) (report : Outcome) : Bool :=
  ownsDiff && decide (report = .rejected)

def retainsDiff (ownsDiff : Bool) (report : Outcome) : Bool :=
  ownsDiff && !mayRollback ownsDiff report

def mayPublishReportFor (diff : Outcome) : Bool :=
  decide (diff ≠ .unconfirmed)

def exitCode (primary delivery : Nat) : Nat :=
  if primary = 0 then delivery else primary

theorem admitted_without_receipt_is_unconfirmed :
    classify true .missing = .unconfirmed := rfl

theorem stopped_before_admission_cannot_publish :
    classify false .missing = .rejected := rfl

theorem rollback_requires_a_definite_report_failure (ownsDiff : Bool) (report : Outcome)
    (permission : mayRollback ownsDiff report = true) :
    ownsDiff = true ∧ report = .rejected := by
  simpa [mayRollback] using permission

/-- A report that could already exist retains the required session-owned diff. -/
theorem possible_report_keeps_its_diff (report : Outcome)
    (possible : report = .confirmed ∨ report = .unconfirmed) :
    retainsDiff true report = true := by
  rcases possible with rfl | rfl <;> rfl

theorem completed_installation_keeps_its_diff (acceptsReceipt : Bool) :
    retainsDiff true (observe .installed acceptsReceipt) = true := by
  cases acceptsReceipt <;> rfl

theorem completed_failure_permits_rollback_iff_observed (acceptsReceipt : Bool) :
    mayRollback true (observe .failed acceptsReceipt) = acceptsReceipt := by
  cases acceptsReceipt <;> rfl

theorem installed_with_failed_alias_cleanup_keeps_its_diff (acceptsReceipt : Bool) :
    retainsDiff true (observe .installedAliasFailed acceptsReceipt) = true := by
  cases acceptsReceipt <;> rfl

theorem receiving_failed_alias_cleanup_confirms_installation :
    observe .installedAliasFailed true = .confirmed := rfl

theorem unconfirmed_diff_blocks_a_new_report :
    mayPublishReportFor .unconfirmed = false := rfl

theorem a_delivery_error_preserves_the_primary_code (primary delivery : Nat)
    (existing : primary ≠ 0) : exitCode primary delivery = primary := by
  simp [exitCode, existing]

example : (classify true .missing) ≠ .rejected := by decide
example : mayRollback true (classify true .missing) ≠ true := by decide

end HoiminOracle.ReduceFinalPublication
