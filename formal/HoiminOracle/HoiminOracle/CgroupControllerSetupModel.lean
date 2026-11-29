namespace HoiminOracle.CgroupControllerSetup

structure Required where
  memory : Bool
  pids : Bool
  deriving DecidableEq

def all : Required := ⟨true, true⟩

def missing (enabled : Required) : Required :=
  ⟨!enabled.memory, !enabled.pids⟩

structure Subtree where
  required : Required
  other : Bool

def applyEnable (before : Subtree) (request : Required) : Subtree :=
  { before with required := ⟨before.required.memory || request.memory,
    before.required.pids || request.pids⟩ }

inductive Readback where
  | unreadable | observed (controllers : Required)

inductive Decision where
  | enabled (reported : Nat) | repair | missing | readFailed
  deriving DecidableEq

def verify (repairAvailable : Bool) (acceptedWrites : Nat) : Readback → Decision
  | .unreadable => .readFailed
  | .observed controllers =>
    if controllers = all then .enabled acceptedWrites
    else if repairAvailable then .repair else .missing

theorem enable_preserves_unrelated_controls (before : Subtree) (request : Required) :
    (applyEnable before request).other = before.other := rfl

theorem requests_only_missing_controllers (enabled : Required) :
    ((missing enabled).memory = true ↔ enabled.memory = false) ∧
    ((missing enabled).pids = true ↔ enabled.pids = false) := by
  simp [missing]

theorem allowed_writes_require_available_controllers (available : Required)
    (allowed : available = all) : available.memory = true ∧ available.pids = true := by
  simp [allowed, all]

theorem report_requires_complete_readback (repairAvailable : Bool) (accepted reported : Nat)
    (readback : Readback) (success : verify repairAvailable accepted readback = .enabled reported) :
    readback = .observed all ∧ reported = accepted := by
  cases readback with
  | unreadable => simp [verify] at success
  | observed controllers =>
    by_cases complete : controllers = all
    · simp_all [verify]
    · cases repairAvailable <;> simp_all [verify]

theorem recoverable_drift_can_be_corrected_once (first second : Required) (accepted : Nat)
    (firstIncomplete : first ≠ all) (secondIncomplete : second ≠ all) :
    verify true accepted (.observed first) = .repair ∧
    verify false accepted (.observed second) = .missing := by
  simp [verify, firstIncomplete, secondIncomplete]

theorem correction_is_recomputed_from_readback (observed : Required) (other : Bool) :
    (applyEnable ⟨observed, other⟩ (missing observed)).required = all := by
  obtain ⟨memory, pids⟩ := observed
  cases memory <;> cases pids <;> rfl

example : verify true 1 (.observed ⟨false, true⟩) ≠ .missing := by decide
example : verify true 1 .unreadable ≠ .enabled 1 := by decide

end HoiminOracle.CgroupControllerSetup
