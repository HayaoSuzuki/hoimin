import HoiminOracle.CancellationPoolDrain

namespace HoiminOracle.TimedAdmission

-- Both signals are shared. Only the process token is inspected at
-- entry. The external flag is read under the spawn lock after setup.
inductive Phase where
  | idle | queued | setup | entryCancelled | entryExpired | cancelled | expired | attempted
  deriving Repr, DecidableEq, BEq

inductive Action where
  | advance (ticks : Nat)
  | publish
  | stop
  | enter (id : Nat)
  | admit (id : Nat)
  deriving Repr, DecidableEq, BEq

structure State where
  now : Nat := 0
  published : Option Nat := none
  stopped : Bool := false
  task : Nat → Phase

def initial (width : Nat) : State :=
  { task := fun i => if i < width then .queued else .idle }

def State.set (s : State) (id : Nat) (p : Phase) : State :=
  { s with task := fun i => if i = id then p else s.task i }

def entry (s : State) (deadline : Nat) : Phase :=
  if s.stopped then .entryCancelled
  else if deadline ≤ s.now then .entryExpired else .setup

def admission (s : State) (deadline : Nat) : Phase :=
  if s.published.isSome || s.stopped then .cancelled
  else if deadline ≤ s.now then .expired else .attempted

def step (deadline : Nat) (s : State) : Action → Option State
  | .advance ticks => some { s with now := s.now + ticks }
  | .publish => if s.published.isSome then none else some { s with published := some s.now }
  | .stop => if s.stopped then none else some { s with stopped := true }
  | .enter id => if s.task id = .queued then some (s.set id (entry s deadline)) else none
  | .admit id => if s.task id = .setup then some (s.set id (admission s deadline)) else none

def run (deadline : Nat) (s : State) : List Action → Option State
  | [] => some s
  | a :: rest => (step deadline s a).bind fun next => run deadline next rest

variable {s t : State} {deadline : Nat} {a : Action} {actions : List Action}

theorem setup_iff :
    entry s deadline = .setup ↔ s.stopped = false ∧ s.now < deadline := by
  unfold entry
  grind

theorem attempt_iff :
    admission s deadline = .attempted ↔
      s.published = none ∧ s.stopped = false ∧ s.now < deadline := by
  cases p : s.published <;> simp [admission, p] <;> grind

-- The earlier cutoff rule assumes the process token was live at entry.
-- Publication does not short-circuit an already expired entry.
theorem cutoff (start : Nat) (entered : start < deadline) :
    admission s deadline =
      match ProcessSpawnCutoff.admit ⟨start, s.now, deadline, s.published.isSome || s.stopped⟩ with
      | .attempted => .attempted
      | .cancelled => .cancelled
      | .expired => .expired := by
  simp [ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared, entered, admission]
  split <;> simp_all
  split <;> simp_all

def closed (deadline : Nat) (s : State) : Prop :=
  s.published ≠ none ∨ s.stopped = true ∨ deadline ≤ s.now

theorem closed_step (shut : closed deadline s) (ok : step deadline s a = some t) (i : Nat) :
    closed deadline t ∧ (t.task i = .attempted ↔ s.task i = .attempted) := by
  have denied : admission s deadline ≠ .attempted := by
    intro h
    have := attempt_iff.mp h
    unfold closed at shut
    grind
  have early : entry s deadline ≠ .attempted := by unfold entry; grind
  unfold closed at *
  cases a <;> simp [step] at ok <;> first
    | subst t; simp; grind
    | obtain ⟨guard, rfl⟩ := ok; simp [State.set] <;> grind

theorem closed_run (shut : closed deadline s) (ok : run deadline s actions = some t) (i : Nat) :
    closed deadline t ∧ (t.task i = .attempted ↔ s.task i = .attempted) := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact ⟨shut, Iff.rfl⟩
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨blocked, same⟩ := closed_step shut h i
    obtain ⟨done, unchanged⟩ := ih blocked tail
    exact ⟨done, unchanged.trans same⟩

end HoiminOracle.TimedAdmission
