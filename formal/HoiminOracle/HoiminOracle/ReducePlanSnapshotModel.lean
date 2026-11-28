namespace HoiminOracle.ReducePlanSnapshot

/-- Symbols identify decoded fields and the digest of the same captured bytes. -/
structure Snapshot where
  config : Nat
  sources : List Nat
  candidates : List Nat
  digest : Nat
  deriving DecidableEq

inductive Phase
  | ready
  | validating (captured : Snapshot)
  | checked (captured : Snapshot)
  | rejected
  | prepared (evidence : Snapshot)
  deriving DecidableEq

structure State where
  path : Option Snapshot
  phase : Phase

inductive Event
  | capture
  | change (replacement : Option Snapshot)
  | validate (accepted : Bool)
  | prepare

def step (state : State) (event : Event) : State :=
  match state.phase, event with
  | .ready, .capture =>
    { state with phase := state.path.elim .rejected .validating }
  | .validating _, .change replacement | .checked _, .change replacement =>
    { state with path := replacement }
  | .validating captured, .validate accepted =>
    { state with phase := if accepted then .checked captured else .rejected }
  | .checked captured, .prepare => { state with phase := .prepared captured }
  | _, _ => state

def run (state : State) (events : List Event) : State := events.foldl step state

def coherent (original : Snapshot) (state : State) : Prop :=
  match state.phase with
  | .ready => state.path = some original
  | .validating captured | .checked captured | .prepared captured => captured = original
  | .rejected => True

theorem step_preserves_coherence (original : Snapshot) (state : State) (event : Event)
    (holds : coherent original state) : coherent original (step state event) := by
  cases state with
  | mk path phase =>
    cases phase <;> cases event <;> simp_all [coherent, step]
    rename_i accepted
    cases accepted <;> simp_all

theorem run_preserves_coherence (original : Snapshot) (state : State) (events : List Event)
    (holds : coherent original state) : coherent original (run state events) := by
  induction events generalizing state with
  | nil => exact holds
  | cons event rest ih => exact ih (step state event) (step_preserves_coherence _ _ _ holds)

theorem prepared_evidence_is_original (original evidence : Snapshot) (events : List Event)
    (prepared : (run ⟨some original, .ready⟩ events).phase = .prepared evidence) :
    evidence = original := by
  have holds := run_preserves_coherence original ⟨some original, .ready⟩ events rfl
  simpa [coherent, prepared] using holds

theorem rejected_stays_rejected (state : State) (events : List Event)
    (rejected : state.phase = .rejected) : (run state events).phase = .rejected := by
  induction events generalizing state with
  | nil => exact rejected
  | cons event rest ih => exact ih (step state event) (by simp [step, rejected])

private def original : Snapshot := ⟨1, [10], [20], 30⟩
private def replacement : Snapshot := ⟨2, [11], [21], 31⟩
private def start : State := ⟨some original, .ready⟩

example : (run start [.capture, .change (some replacement), .validate true, .prepare]).phase =
    .prepared original := rfl

example : (run start [.capture, .validate true, .change none, .prepare]).phase =
    .prepared original := rfl

example : (run start [.capture, .change (some replacement), .validate false, .prepare]).phase =
    .rejected := rfl

private def reopen (state : State) : Phase := state.path.elim .rejected .prepared

example : reopen (run start [.capture, .change (some replacement), .validate true]) ≠
    .prepared original := by decide

example : reopen (run start [.capture, .change none, .validate true]) ≠
    .prepared original := by decide

end HoiminOracle.ReducePlanSnapshot
