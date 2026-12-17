import Std

namespace HoiminOracle.ManagedEnvironment

inductive Slot where
  | unused | creating | resetting | ready | running | dirty | retired | destroying | done | leaked
  deriving DecidableEq, Repr, Inhabited

inductive Event where
  | create | reset | seeded | failed | launch | pass | kill | timeout | reaped
  | destroy | removed | leak
  deriving DecidableEq, Repr, Inhabited

-- Project the global gate onto one handle. Closed blocks new work. Drained
-- additionally certifies quiescence of ALL peers. A stopped child can no
-- longer use its resource. No recovery after a failed or interrupted hook.
inductive Gate where
  | accepting | closed | drained
  deriving DecidableEq, Repr

def step (g : Gate) (s : Slot) (e : Event) : Option Slot :=
  match g, s, e with
  | .accepting, .unused, .create => some .creating
  | .accepting, .dirty, .reset => some .resetting
  | .accepting, .creating, .seeded | .accepting, .resetting, .seeded => some .ready
  | _, .creating, .failed | _, .resetting, .failed => some .retired
  | .accepting, .ready, .launch => some .running
  | _, .running, .pass | _, .running, .kill | _, .running, .timeout => some .dirty
  | .closed, .creating, .reaped | .closed, .resetting, .reaped
  | .closed, .ready, .reaped | .closed, .running, .reaped => some .retired
  | .drained, .dirty, .destroy | .drained, .retired, .destroy => some .destroying
  | .drained, .destroying, .removed => some .done
  | .drained, .destroying, .leak => some .leaked
  | _, _, _ => none

theorem admission (g : Gate) (s : Slot) :
    step g s .launch = some .running ↔ g = .accepting ∧ s = .ready := by
  cases g <;> cases s <;> decide

theorem ready_requires_seed (g : Gate) (s : Slot) (e : Event)
    (h : step g s e = some .ready) :
    e = .seeded ∧ (s = .creating ∨ s = .resetting) := by
  cases e <;> simp [step] at h <;> split at h <;> simp_all

theorem only_test_kills (g : Gate) (s d : Slot) (h : step g s .kill = some d) :
    s = .running ∧ d = .dirty := by
  cases s <;> simp [step] at h <;> exact ⟨rfl, h.symm⟩

theorem destroy_after_drain (g : Gate) (s : Slot)
    (h : (step g s .destroy).isSome) : g = .drained ∧ (s = .retired ∨ s = .dirty) := by
  cases g <;> cases s <;> simp_all [step]

def quarantine (s : Slot) : Bool := [.retired, .destroying, .done, .leaked].contains s

theorem closed_under_steps {g : Gate} {s d : Slot} {e : Event}
    (q : quarantine s) (h : step g s e = some d) : quarantine d := by
  cases s <;> simp [quarantine] at q <;> simp [step] at h <;> split at h <;> simp_all [quarantine]

-- Only count accepted events. Allow arbitrary gate observations here to
-- make the local safety claim independent of the order of peer completions.
inductive Trace : Slot → List Event → Slot → Prop where
  | nil (s : Slot) : Trace s [] s
  | cons {s d t : Slot} {g : Gate} {e : Event} {es : List Event} :
      step g s e = some d → Trace d es t → Trace s (e :: es) t

theorem no_readmission {s t : Slot} {es : List Event}
    (h : Trace s es t) (q : quarantine s) : Event.launch ∉ es ∧ quarantine t := by
  induction h with
  | nil => exact ⟨by simp, q⟩
  | @cons s d t g e es head _ ih =>
    obtain ⟨rest, final⟩ := ih (closed_under_steps q head)
    have ne : e ≠ .launch := by
      intro he
      subst e
      cases s <;> simp_all [quarantine, step]
    exact ⟨by simp [Ne.symm ne, rest], final⟩

def allocated (s : Slot) : Nat := if s == .unused then 0 else 1
def destroyed (s : Slot) : Nat := if [.destroying, .done, .leaked].contains s then 1 else 0

theorem accounting {s t : Slot} {es : List Event} (h : Trace s es t) :
    allocated s + es.count .create = allocated t ∧
    destroyed s + es.count .destroy = destroyed t := by
  induction h with
  | nil => simp
  | @cons s d t g e es head _ ih =>
    have balance : allocated s + (if e == .create then 1 else 0) = allocated d ∧
        destroyed s + (if e == .destroy then 1 else 0) = destroyed d := by
      unfold step at head
      split at head <;> simp at head <;> subst d <;> decide
    simp only [List.count_cons]
    omega

theorem bounds {t : Slot} {es : List Event} (h : Trace .unused es t) :
    es.count .destroy ≤ es.count .create ∧ es.count .create ≤ 1 := by
  have a := accounting h
  cases t <;> simp [allocated, destroyed] at a <;> omega

end HoiminOracle.ManagedEnvironment
