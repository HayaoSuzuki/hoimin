import HoiminOracle.AnalysisDiagnostics

namespace HoiminOracle.AnalysisDiagnostics

private theorem advance_invariant {i : Input} {s : State} {sent acks : List Nat}
    {e : Event} {k : Nat} (h : Invariant i s sent acks)
    (prefixSent : sent = i.diagnostics.take k)
    (nextAcks : acks ++ record e .accepted = List.range k)
    (bound : k ≤ i.diagnostics.length) :
    let c := advance i s k
    Invariant i c.state (sent ++ c.emitted.toList) (acks ++ record e c.reply) := by
  unfold advance
  split
  · rename_i msg atIndex
    obtain ⟨lt, _⟩ := List.getElem?_eq_some_iff.mp atIndex
    refine ⟨lt, ?_, nextAcks⟩
    simp [State.issued, List.take_add_one, atIndex, prefixSent]
  · rename_i missing
    have eq : k = i.diagnostics.length := Nat.le_antisymm bound
      (List.getElem?_eq_none_iff.mp missing)
    subst k
    split
    · rename_i request ok
      exact ⟨ok, by simpa [State.issued] using prefixSent, nextAcks⟩
    · cases e <;> simpa [reject, record] using h

private theorem step_invariant {i : Input} {s : State} {sent acks : List Nat}
    {e : Event} {c : Change} (h : Invariant i s sent acks) (ran : step i s e = some c) :
    Invariant i c.state (sent ++ c.emitted.toList) (acks ++ record e c.reply) := by
  unfold step at ran
  split at ran
  · cases ran
    exact advance_invariant h h.2.1
      (by simpa [record, State.acknowledged] using h.2.2) (Nat.zero_le _)
  · split at ran
    · cases ran
      simpa [record, reject] using h
    · split at ran
      · rename_i eq
        subst eq
        cases ran
        apply advance_invariant h h.2.1 _ h.1
        rw [h.2.2]
        exact (List.range_succ).symm
      · contradiction
  · cases ran
    simpa [record, Invariant, State.valid, State.issued, State.acknowledged] using h
  all_goals
    repeat' split at ran
    all_goals cases ran <;> simpa [record, reject] using h

theorem Reached.invariant {i : Input} {s : State} {sent acks : List Nat}
    (path : Reached i s sent acks) : Invariant i s sent acks := by
  induction path with
  | start => simp [Invariant, State.valid, State.issued, State.acknowledged]
  | next _ ran ih => exact step_invariant ih ran

theorem handoff_order {i : Input} {r : Request} {sent acks : List Nat}
    (path : Reached i (.released r) sent acks) :
    handoff i = .ok r ∧ sent = i.diagnostics ∧ acks = List.range i.diagnostics.length := by
  simpa [Invariant, State.valid, State.issued, State.acknowledged] using path.invariant

theorem one_pending {i : Input} {k : Nat} {sent acks : List Nat}
    (path : Reached i (.warning k) sent acks) :
    k < i.diagnostics.length ∧ sent = i.diagnostics.take (k + 1) ∧
      acks = List.range k ∧ sent.length = acks.length + 1 := by
  obtain ⟨valid, hs, ha⟩ := path.invariant
  change k < i.diagnostics.length at valid
  refine ⟨valid, hs, ha, ?_⟩
  simp [hs, ha, State.issued, State.acknowledged, Nat.min_eq_left valid]

theorem stopped_closed {i : Input} {k : Nat} {r : Stop} {e : Event} {c : Change}
    (ran : step i (.stopped k r) e = some c) :
    c.state = .stopped k r ∧ c.reply ≠ .accepted ∧ c.emitted = none := by
  cases e <;> simp only [step] at ran
  all_goals
    repeat' split at ran
    all_goals cases ran <;> simp [reject]

theorem last_ack_invalid {i : Input} {k : Nat} {err : Error}
    (last : i.diagnostics.length = k + 1) (invalid : handoff i = .error err) :
    step i (.warning k) (.ack k) = some (reject (.warning k) (.invalid err)) := by
  have missing : i.diagnostics[k+1]? = none := List.getElem?_eq_none_iff.mpr (by omega)
  simp [step, advance, missing, invalid]

theorem refused_unchanged {i : Input} {s : State} {e : Event} {c : Change}
    (ran : step i s e = some c) (refused : c.reply ≠ .accepted) :
    c.state = s ∧ c.emitted = none := by
  unfold step at ran
  split at ran
  all_goals
    try unfold advance at ran
    repeat' split at ran
    all_goals cases ran <;> first | exact ⟨rfl, rfl⟩ | exact False.elim (refused rfl)

-- There is a path to every valid handoff. Its construction supplies the
-- acknowledgements, so it makes no assumption of scheduler fairness.
private theorem advance_reachable {i : Input} {s : State} {e : Event} {k : Nat}
    {sent acks : List Nat} (path : Reached i s sent acks)
    (ran : step i s e = some (advance i s k)) :
    ∃ log ids, Reached i (advance i s k).state log ids :=
  ⟨_, _, .next path ran⟩

theorem can_release {i : Input} {r : Request} (ok : handoff i = .ok r) :
    Reached i (.released r) i.diagnostics (List.range i.diagnostics.length) := by
  have upto : ∀ k, k ≤ i.diagnostics.length →
      ∃ prior sent acks, Reached i (advance i prior k).state sent acks := by
    intro k
    induction k with
    | zero =>
      intro _
      exact ⟨.analyzing, advance_reachable .start (e := .finish) rfl⟩
    | succ k ih =>
      intro bound
      obtain ⟨prior, sent, acks, path⟩ := ih (by omega)
      have here : k < i.diagnostics.length := bound
      simp only [advance, List.getElem?_eq_getElem here] at path
      exact ⟨.warning k, advance_reachable path (e := .ack k) (by simp [step])⟩
  obtain ⟨prior, sent, acks, path⟩ := upto i.diagnostics.length (by omega)
  simp [advance, ok] at path
  obtain ⟨_, rfl, rfl⟩ := handoff_order path
  exact path

end HoiminOracle.AnalysisDiagnostics
