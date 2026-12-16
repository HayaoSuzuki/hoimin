import HoiminOracle.SharedAdmissionProofs

namespace HoiminOracle.SharedAdmission

open AdmissionReads (Point)

-- Keep only what this worker saw. In particular a token publication
-- between its two token reads must not be moved to entry.
structure Samples where
  entryToken : Bool := false
  entryClock : Nat := 0
  external : Bool := false
  token : Bool := false
  finalClock : Nat := 0
  deriving Repr, DecidableEq

def Samples.observe (r : Samples) (s : State) : Point → Samples
  | .entryToken => { r with entryToken := decide (s.token = .set) }
  | .entryClock => { r with entryClock := s.now }
  | .externalLock => { r with external := decide (s.external = .set) }
  | .tokenLock => { r with token := decide (s.token = .set) }
  | .finalClock => { r with finalClock := s.now }
  | .spawn => r

-- Canonicalize a signal to the first read that observed it. Only
-- the two sampled times affect the single-worker decision.
def Samples.time (r : Samples) : AdmissionReads.Clock := fun p =>
  if p.index ≤ 2 then r.entryClock else max r.entryClock r.finalClock

theorem time_monotone (r : Samples) : AdmissionReads.monotone r.time := by
  intro p q order
  unfold Samples.time
  split <;> split <;> omega

def Samples.outcome (r : Samples) (d : Nat) : Point :=
  let signals : AdmissionReads.Requests :=
    ⟨if r.external then 3 else 0, if r.entryToken then 1 else if r.token then 4 else 0⟩
  AdmissionReads.last signals r.time d

theorem outcome_eq (r : Samples) (d : Nat) :
    r.outcome d =
      if r.entryToken then .entryToken else if d ≤ r.entryClock then .entryClock
      else if r.external then .externalLock else if r.token then .tokenLock
      else if d ≤ r.finalClock then .finalClock else .spawn := by
  cases h : r.entryToken <;> cases t : r.token <;> cases g : r.external <;>
    simp [Samples.outcome, Samples.time, AdmissionReads.last, AdmissionReads.checkEntry,
      AdmissionReads.checkSpawn, AdmissionReads.published, AdmissionReads.stopped,
      AdmissionReads.requested, Point.index, h, g, t] <;> grind

def Samples.agree (r : Samples) (d : Nat) : Cursor → Prop
  | .next .entryToken => True
  | .next .entryClock => r.entryToken = false
  | .next .externalLock => r.entryToken = false ∧ r.entryClock < d
  | .next .tokenLock => r.entryToken = false ∧ r.entryClock < d ∧ r.external = false
  | .next .finalClock =>
      r.entryToken = false ∧ r.entryClock < d ∧ r.external = false ∧ r.token = false
  | .next .spawn =>
      r.entryToken = false ∧ r.entryClock < d ∧ r.external = false ∧ r.token = false ∧
        r.finalClock < d
  | .done p => r.outcome d = p

def collect (r : Samples) (s : State) (i : Nat) : Action → Samples
  | .read j p => if j = i then r.observe s p else r
  | _ => r

variable {d i : Nat} {s t : State} {a : Action} {actions : List Action} {r : Samples}

theorem agree_step (before : r.agree d (s.task i)) (ok : step d s a = some t) :
    (collect r s i a).agree d (t.task i) := by
  cases a with
  | advance n =>
    simp [step] at ok
    subst t
    exact before
  | request c | publish c =>
    cases c <;> simp [step] at ok <;> obtain ⟨_, rfl⟩ := ok <;> exact before
  | read j p =>
    simp only [step, read] at ok
    split at ok
    · contradiction
    rename_i guard
    have old : s.task j = .next p := by simpa using guard
    cases p <;> simp only at ok
    all_goals split at ok <;> try split at ok
    all_goals first | contradiction | obtain rfl := Option.some.inj ok
    all_goals by_cases eq : j = i
    all_goals first
      | simpa [collect, put, eq, Ne.symm eq] using before
      | subst j
        simp [old, Samples.agree] at before
        simp [collect, put, Samples.observe, Samples.agree, outcome_eq] <;> grind

def replay (d i : Nat) (s : State) (r : Samples) : List Action → Option Samples
  | [] => some r
  | a :: rest => (step d s a).bind fun t => replay d i t (collect r s i a) rest

theorem project (before : r.agree d (s.task i)) (ok : run d s actions = some t) :
    ∃ samples, replay d i s r actions = some samples ∧ samples.agree d (t.task i) := by
  induction actions generalizing s r with
  | nil => obtain rfl := Option.some.inj ok; exact ⟨r, rfl, before⟩
  | cons a rest ih =>
    obtain ⟨_, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨data, projected, valid⟩ := ih (agree_step before h) tail
    exact ⟨data, by simp [replay, h, projected], valid⟩

theorem single_worker (ok : run d {} actions = some t)
    {p : Point} (done : t.task i = .done p) :
    ∃ samples, replay d i {} {} actions = some samples ∧ samples.outcome d = p := by
  obtain ⟨data, projected, valid⟩ := project (r := {}) (i := i) (by trivial) ok
  exact ⟨data, projected, by simpa [done, Samples.agree] using valid⟩

end HoiminOracle.SharedAdmission
