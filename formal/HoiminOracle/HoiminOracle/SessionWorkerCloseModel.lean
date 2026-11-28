namespace HoiminOracle.SessionWorkerClose

inductive Stage where
  | held | dropping | ownershipReleased | closed
  deriving DecidableEq

def lockHeld (startedLocked : Bool) : Stage → Bool
  | .held | .dropping => startedLocked
  | .ownershipReleased | .closed => false

def weakAvailable : Stage → Bool
  | .held => true
  | _ => false

def completionObserved (stage : Stage) : Bool := decide (stage = .closed)

theorem weak_can_expire_while_the_lock_is_held :
    weakAvailable .dropping = false ∧ lockHeld true .dropping = true := ⟨rfl, rfl⟩

theorem releasing_the_lock_can_precede_notification :
    lockHeld true .ownershipReleased = false ∧ completionObserved .ownershipReleased = false := by
  decide

theorem completion_proves_resources_were_released (startedLocked : Bool) (stage : Stage)
    (observed : completionObserved stage = true) : lockHeld startedLocked stage = false := by
  simp [completionObserved] at observed
  simp [observed, lockHeld]

end HoiminOracle.SessionWorkerClose
