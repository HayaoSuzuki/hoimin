import HoiminOracle.SharedAdmission

namespace HoiminOracle.SharedAdmission

variable {d i : Nat} {s t : State} {a : Action} {actions : List Action}

theorem valid_step (valid : s.valid) (ok : step d s a = some t) : t.valid := by
  intro j
  have old := valid j
  cases a with
  | advance n =>
    simp [step] at ok
    subst t
    exact old
  | request channel =>
    cases channel <;> simp [step] at ok <;> obtain ⟨_, rfl⟩ := ok <;> simp <;> grind
  | publish channel =>
    cases channel <;> simp [step] at ok <;> obtain ⟨_, rfl⟩ := ok <;>
      simp <;> grind [Owner.inner]
  | read k p =>
    have focus := valid k
    simp only [step, read] at ok
    split at ok
    · contradiction
    cases p <;> simp only at ok
    all_goals split at ok <;> try split at ok
    all_goals first | contradiction | obtain rfl := Option.some.inj ok
    all_goals simp only [put]; grind

theorem valid_run (valid : s.valid) (ok : run d s actions = some t) : t.valid := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact valid
  | cons a rest ih =>
    obtain ⟨_, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    exact ih (valid_step valid h) tail

theorem reachable (ok : run d {} actions = some t) : t.valid :=
  valid_run (by simp [State.valid]) ok

-- A worker at the call site has already passed the time check. Count
-- exactly those permissions that have not yet been used.
def permit (s : State) (i : Nat) : Nat :=
  if s.task i = .next .spawn then 1 else 0

def used (i : Nat) : Action → Nat
  | .read j .spawn => if j = i then 1 else 0
  | _ => 0

theorem balance_step (valid : s.valid) (closed : s.closed d)
    (ok : step d s a = some t) (j : Nat) :
    t.closed d ∧ permit t j + used j a = permit s j := by
  unfold State.closed at *
  cases a with
  | advance n =>
    simp [step] at ok
    subst t
    simp [permit, used]
    grind
  | request channel | publish channel =>
    cases channel <;> simp [step] at ok <;> obtain ⟨_, rfl⟩ := ok <;>
      simp [permit, used] <;> grind
  | read k p =>
    have focus := valid k
    simp only [step, read] at ok
    split at ok
    · contradiction
    cases p <;> simp only at ok
    all_goals split at ok <;> try split at ok
    all_goals first | contradiction | obtain rfl := Option.some.inj ok
    all_goals simp [permit, used, put] <;> grind

theorem balance (valid : s.valid) (closed : s.closed d)
    (ok : run d s actions = some t) (j : Nat) :
    t.closed d ∧ permit t j + (actions.map (used j)).sum = permit s j := by
  induction actions generalizing s with
  | nil =>
    obtain rfl := Option.some.inj ok
    simpa using closed
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨shut, first⟩ := balance_step valid closed h j
    obtain ⟨final, restCount⟩ := ih (valid_step valid h) shut tail
    refine ⟨final, ?_⟩
    simp only [List.map_cons, List.sum_cons]
    omega

theorem after_cutoff (valid : s.valid) (late : d ≤ s.now)
    (ok : run d s actions = some t) (j : Nat)
    (called : 0 < (actions.map (used j)).sum) :
    s.owner = .both j ∧ s.task j = .next .spawn ∧
      (actions.map (used j)).sum = 1 ∧
      ∀ k, k ≠ j → (actions.map (used k)).sum = 0 := by
  have count := (balance valid (Or.inl late) ok j).2
  have ready : s.task j = .next .spawn := by unfold permit at count; split at count <;> grind
  have owns := (valid j).2.1.mp (Or.inr ready)
  refine ⟨owns, ready, ?_, ?_⟩
  · simp [permit, ready] at count
    omega
  · intro k other
    have none : s.task k ≠ .next .spawn := by
      intro h
      exact other (Owner.both.inj (((valid k).2.1.mp (Or.inr h)).symm.trans owns))
    have eq := (balance valid (Or.inl late) ok k).2
    simp [permit, none] at eq
    exact eq.2

theorem after_publication (valid : s.valid)
    (signal : s.external = .set ∨ s.token = .set)
    (ok : run d s actions = some t) (j : Nat) :
    (actions.map (used j)).sum = 0 := by
  have none : s.task j ≠ .next .spawn := by
    have := valid j
    grind
  have eq := (balance valid (Or.inr signal) ok j).2
  simp [permit, none] at eq
  exact eq.2

end HoiminOracle.SharedAdmission
