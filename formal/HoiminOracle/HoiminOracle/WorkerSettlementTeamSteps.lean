import HoiminOracle.WorkerSettlementTeam

namespace HoiminOracle.WorkerSettlement.Team

-- Each existing position either stays put or takes one local step.
def Advances (session : Bool) (xs ys : List Worker) : Prop :=
  ∀ (i : Nat) (w : Worker), xs[i]? = some w →
    ∃ v : Worker, ys[i]? = some v ∧
      (v = w ∨ ∃ e c, step session w.phase e = some c ∧ v = ⟨c.phase, w.log.append c.delta⟩)

namespace Advances
variable {xs ys : List Worker} {session : Bool}

theorem refl (xs : List Worker) : Advances session xs xs :=
  fun _ w found => ⟨w, found, Or.inl rfl⟩

theorem withdrawn (session : Bool) (xs : List Team.Worker) :
    Advances session xs (xs.map (Team.Worker.withdraw session)) := by
  intro i w found
  exact ⟨w.withdraw session, by simp [found], Or.inr ⟨.stop, stop session w.phase, rfl, rfl⟩⟩

theorem update {e : Input} {n : Nat}
    (ok : Team.update session e xs n = some ys) : Advances session xs ys := by
  induction xs generalizing n ys with
  | nil => simp [Team.update] at ok
  | cons first rest ih =>
    cases n with
    | zero =>
      cases ran : step session first.phase e with
      | none => simp [Team.update, ran] at ok
      | some c =>
        simp [Team.update, ran] at ok
        subst ys
        intro i w found
        cases i with
        | zero =>
          simp at found
          subst w
          exact ⟨_, rfl, Or.inr ⟨e, c, ran, rfl⟩⟩
        | succ i => exact refl rest i w found
    | succ n =>
      simp only [Team.update, Option.map_eq_some_iff] at ok
      obtain ⟨tail, ran, rfl⟩ := ok
      intro i w found
      cases i with
      | zero => exact refl (first :: rest) 0 w found
      | succ i => exact ih ran i w found

theorem team {a b : Team.State} {cmd : Team.Command}
    (ok : Team.transition session a cmd = some b) : Advances session a.workers b.workers := by
  rcases a with ⟨workers, mode, exhausted, cause⟩
  cases mode <;> cases cmd <;> simp only [Team.transition] at ok <;> try contradiction
  · unfold Team.normal at ok
    simp only [bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, _, _, ran, eq⟩ := ok
    cases eq
    exact update ran
  · split at ok
    · cases ok
      exact refl _
    · cases ok
      exact withdrawn _ _
  · simp only [bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, _, _, _, eq⟩ := ok
    cases eq
    exact refl _
  · simp only [bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, _, _, ran, eq⟩ := ok
    cases eq
    exact update ran
  all_goals
    repeat' split at ok
    all_goals cases ok <;> first | exact refl _ | exact withdrawn _ _

end Advances
end HoiminOracle.WorkerSettlement.Team
