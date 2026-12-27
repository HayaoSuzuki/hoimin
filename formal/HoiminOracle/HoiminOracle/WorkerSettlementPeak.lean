import HoiminOracle.WorkerSettlementCapacity

namespace HoiminOracle.WorkerSettlement.Stream

-- Allocate the next read after the occupied prefix. No worker in that
-- prefix has replied to its lookup, apply, or capped start request yet.
private theorem schedule_prefix (xs ys : List Slot)
    (used : ∀ x ∈ xs, occupied x = true) :
    schedule (xs ++ ys) false = xs ++ schedule ys false := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    have head := used x (by simp)
    have tail := ih (fun y member => used y (List.mem_cons_of_mem _ member))
    have idle : (x == Slot.idle) = false := by cases x <;> first | rfl | contradiction
    have read : Slot.reading ≠ x := by intro e; subst x; contradiction
    unfold schedule at tail ⊢
    simp [List.idxOf_cons, read, idle] at tail ⊢
    split <;> simp [*] at tail ⊢ <;> exact tail

private theorem assign (xs ys : List Slot) (x : Slot) :
    (xs ++ .reading :: ys).set xs.length x = (xs ++ [x]) ++ ys := by
  induction xs <;> simp_all

private def AtPeak (p : Plan) (n : Nat) : Prop :=
  ∃ (s : State) (xs : List Slot), Reached p s ∧ s.team.mode = .active ∧
    xs.length = n ∧ (∀ x ∈ xs, occupied x = true) ∧
    s.slots = schedule (xs ++ List.replicate (p.jobs - n) .idle) false ∧
    s.team.workers.length = n ∧
    Team.remaining (s.team.workers.map (Team.Worker.withdraw p.session)) = 2 * n

private theorem reach_peak (p : Plan) (nonempty : 0 < p.total) (n : Nat)
    (bound : n ≤ min p.jobs p.total) : AtPeak p n := by
  induction n with
  | zero =>
    have ne : (p.total == 0) = false := by simpa using Nat.ne_of_gt nonempty
    refine ⟨initial p, [], .start, ?_, rfl, by simp, ?_, rfl, rfl⟩
    all_goals simp [initial, ne]
  | succ n ih =>
    obtain ⟨s, xs, path, active, size, used, slots, loaded, cost⟩ := ih (by omega)
    let ys := List.replicate (p.jobs - (n+1)) Slot.idle
    have available : s.slots = xs ++ .reading :: ys := by
      rw [slots, schedule_prefix _ _ used, show p.jobs - n = p.jobs - (n+1) + 1 by omega,
        List.replicate_succ]
      have noRead : .reading ∉ ys := by simp [ys]
      change xs ++ schedule (.idle :: ys) false = _
      simp [schedule, noRead]
      <;> rfl
    have source : s.slots[n]? = some .reading := by
      rw [available, ← size]
      simp
    have ran : transition p s (.reply n .killed) = some (load p s n) := by
      simp [transition, active, reply, source]
    let slot := if p.lookup n then Slot.lookup n else .busy n
    have more : n < p.total := by omega
    refine ⟨load p s n, xs ++ [slot], path.next ran, ?_, by simp [size], ?_, ?_, ?_, ?_⟩
    · simp [load, loaded, more, resume]
    · intro x member
      simp at member
      rcases member with old | rfl
      · exact used x old
      · unfold slot; split <;> rfl
    · have change := assign xs ys slot
      rw [size] at change
      simp only [load, more, ite_true, resume, available, loaded, change, slot, ys]
    · simp [load, more, resume, loaded]
    · have costOne : Team.outputCost ((p.fresh n).withdraw p.session) = 2 := by
        unfold Plan.fresh
        split <;> rfl
      simp only [load, loaded, more, ite_true, resume, List.map_append, List.map_cons, List.map_nil]
      unfold Team.remaining at cost ⊢
      rw [List.map_append, List.sum_append, cost]
      simp [costOne]
      <;> omega


-- A candidate beyond the cap still needs both
-- synthetic acknowledgements. The bound is attained for every nonempty
-- plan by delaying the first response on each occupied slot.
theorem peak_failure (p : Plan) (workers : 0 < p.jobs) (bodies : 0 < p.total) :
    ∃ s, Reached p s ∧ Failure.enabled s 0 .effect = true ∧
      Failure.cost p.session s .effect =
        2 * min p.jobs p.total + (if p.session then 4 else 3) := by
  obtain ⟨s, xs, path, active, size, used, slots, _, cost⟩ :=
    reach_peak p bodies (min p.jobs p.total) (Nat.le_refl _)
  refine ⟨s, path, ?_, ?_⟩
  · rw [schedule_prefix _ _ used] at slots
    cases xs with
    | nil => simp at size; omega
    | cons x xs =>
      have head := used x (by simp)
      cases x <;> first | contradiction | simp [Failure.enabled, Failure.pending, active, slots]
  · simp [Failure.cost, Team.finalCost, cost, Nat.add_comm]

end HoiminOracle.WorkerSettlement.Stream

namespace HoiminOracle.WorkerSettlement.Failure

private theorem terminal_length {session : Bool} {n k : Nat} {a b c : State}
    (first : advance session n a = some b) (done : respond session b = none)
    (second : advance session k a = some c) (alsoDone : respond session c = none) :
    n = k := by
  induction n generalizing k a with
  | zero =>
    cases first
    cases k
    · rfl
    · simp [advance, done] at second
  | succ n ih =>
    cases k with
    | zero => cases second; simp [advance, alsoDone] at first
    | succ k =>
      cases h : respond session a with
      | none => simp [advance, h] at first
      | some next =>
        simp [advance, h] at first second
        exact congrArg Nat.succ (ih first second)

theorem worst_case (p : Stream.Plan) (workers : 0 < p.jobs) (bodies : 0 < p.total) :
    let bound := 2 * min p.jobs p.total + (if p.session then 4 else 3)
    ∃ s, Stream.Reached p s ∧ enabled s 0 .effect = true ∧
      (∃ last, advance p.session bound (start p.session s .effect) = some last ∧
        request last = .done) ∧
      ∀ (k : Nat) (v : State), k < bound →
        advance p.session k (start p.session s .effect) = some v → respond p.session v ≠ none := by
  obtain ⟨s, reached, possible, costEq⟩ := Stream.peak_failure p workers bodies
  obtain ⟨_, last, ran, done, terminal, _⟩ := recovery reached
  rw [costEq] at ran
  refine ⟨s, reached, possible, ⟨last, ran, done⟩, ?_⟩
  intro k v shorter moved early
  exact (Nat.ne_of_lt shorter) (terminal_length moved early ran terminal)

end HoiminOracle.WorkerSettlement.Failure
