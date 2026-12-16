import HoiminOracle.WorkerSettlementStreamProofs

namespace HoiminOracle.WorkerSettlement

-- Compare by permanent candidate position, not by current physical slot.
def Extends (xs ys : List Team.Worker) : Prop :=
  ∀ (i : Nat) (w : Team.Worker), xs[i]? = some w →
    ∃ (v : Team.Worker) (delta : Journal), ys[i]? = some v ∧ v.log = w.log.append delta

namespace Extends
variable {xs ys zs : List Team.Worker}

theorem refl (xs : List Team.Worker) : Extends xs xs := by
  intro i w found
  exact ⟨w, {}, found, by simp [Journal.append]⟩

theorem trans (left : Extends xs ys) (right : Extends ys zs) : Extends xs zs := by
  intro i w found
  obtain ⟨v, d, mid, logged⟩ := left i w found
  obtain ⟨u, e, last, logged'⟩ := right i v mid
  exact ⟨u, d.append e, last, by simp [logged', logged, Journal.append, Nat.add_assoc]⟩

theorem append (xs ys : List Team.Worker) : Extends xs (xs ++ ys) := by
  intro i w found
  have bound := (List.getElem?_eq_some_iff.mp found).choose
  rw [List.getElem?_append_left bound]
  exact refl _ i w found

theorem of_steps {session : Bool} (ran : Team.Advances session xs ys) : Extends xs ys := by
  intro i w found
  obtain ⟨v, next, rfl | ⟨_, c, _, rfl⟩⟩ := ran i w found
  · exact ⟨_, {}, next, by simp [Journal.append]⟩
  · exact ⟨_, c.delta, next, rfl⟩

end Extends

namespace Stream

variable {p : Plan} {s t : State} {i : Nat} {o : Outcome}

private theorem reply_extends (ok : reply p s i o = some t) :
    Extends s.team.workers t.team.workers := by
  unfold reply at ok
  split at ok
  · cases ok
    unfold load
    dsimp only
    split
    · exact Extends.append _ _
    · exact Extends.refl _
  · rename_i id _
    unfold resolve at ok
    dsimp only at ok
    split at ok
    · cases ok
      exact Extends.refl _
    · rename_i hit _
      split at ok
      · rename_i fresh
        cases ok
        intro k w found
        by_cases same : id = k
        · subst k
          rw [fresh] at found
          cases found
          have bound := (List.getElem?_eq_some_iff.mp fresh).choose
          exact ⟨seed hit, (seed hit).log, List.getElem?_set_self bound, rfl⟩
        · exact ⟨w, {}, (List.getElem?_set_ne same).trans found, by simp [Journal.append]⟩
      · contradiction
  · simp only [work, bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, ran, _, _, eq⟩ := ok
    cases eq
    exact Extends.of_steps (Team.Advances.update ran)
  · contradiction

private theorem delegated_extends {cmd : Team.Command} (ok : delegated p s cmd = some t) :
    Extends s.team.workers t.team.workers := by
  simp only [delegated, bind, Option.bind_eq_some_iff] at ok
  obtain ⟨_, ran, eq⟩ := ok
  cases eq
  exact Extends.of_steps (Team.Advances.team ran)

theorem step_extends {e : Input} (ok : transition p s e = some t) :
    Extends s.team.workers t.team.workers := by
  cases e <;> simp only [transition] at ok
  · split at ok
    · exact reply_extends ok
    · contradiction
  · split at ok
    · exact delegated_extends ok
    · contradiction
  · unfold follow at ok
    dsimp only at ok
    split at ok
    · cases ok
      exact Extends.append _ _
    · split at ok
      · simp only [bind, Option.bind_eq_some_iff] at ok
        obtain ⟨_, _, ran⟩ := ok
        exact delegated_extends ran
      · exact delegated_extends ok

inductive Continuation (p : Plan) (s : State) : State → Prop
  | here : Continuation p s s
  | next {a b e} : Continuation p s a → transition p a e = some b → Continuation p s b

theorem Continuation.history (before : Reached p s) (steps : Continuation p s t) :
    Reached p t ∧ Extends s.team.workers t.team.workers := by
  induction steps with
  | here => exact ⟨before, Extends.refl _⟩
  | next _ ran ih => exact ⟨ih.1.next ran, ih.2.trans (step_extends ran)⟩

-- Once an execution is accepted, every completed continuation reports it
-- at that same position, including a stop while the save is pending.
theorem result_survives_reuse {w : Team.Worker} (before : Reached p s)
    (found : s.team.workers[i]? = some w) (accepted : o ∈ w.log.executions)
    (steps : Continuation p s t) (done : t.team.mode = .done) :
    ∃ v : Team.Worker, t.team.workers[i]? = some v ∧
      v.log.counts = [o.status] ∧ v.log.finishes = [o.status] := by
  obtain ⟨last, history⟩ := steps.history before
  obtain ⟨v, delta, atEnd, logged⟩ := history i w found
  have member := List.mem_of_getElem? atEnd
  have path := last.accounting.journals.localPaths v member
  have finished := (complete last done).2 v member
  refine ⟨v, atEnd, preserved path o ?_ ?_⟩
  · simp [logged, Journal.append, accepted]
  · rw [finished.2.1]
    intro empty
    have := finished.2.2
    simp [empty] at this

end Stream

end HoiminOracle.WorkerSettlement
