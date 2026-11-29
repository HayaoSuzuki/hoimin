namespace HoiminOracle.DiskMonitorJoin

inductive Outcome | waiting | confirmed | unjoined
  deriving DecidableEq

def observe (joined : Option Bool) (budgetExpired : Bool) : Outcome :=
  match joined with
  | some true => .confirmed
  | some false => .unjoined
  | none => if budgetExpired then .unjoined else .waiting

theorem funded_retry_waits_for_pending_join : observe none false = .waiting := rfl

theorem reported_failure_requires_evidence_or_expiry (joined : Option Bool) (budgetExpired : Bool)
    (failed : observe joined budgetExpired = .unjoined) :
    joined = some false ∨ budgetExpired = true := by
  cases joined with
  | none => cases budgetExpired <;> simp [observe] at failed ⊢
  | some joined => cases joined <;> simp [observe] at failed ⊢

theorem confirmed_join_requires_completion (joined : Option Bool) (budgetExpired : Bool)
    (closed : observe joined budgetExpired = .confirmed) : joined = some true := by
  cases joined with
  | none => cases budgetExpired <;> simp [observe] at closed
  | some joined => cases joined <;> simp [observe] at closed ⊢

example : Outcome.unjoined ≠ observe none false := by decide

end HoiminOracle.DiskMonitorJoin
