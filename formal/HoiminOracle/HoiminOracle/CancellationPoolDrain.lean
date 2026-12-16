import HoiminOracle.CancellationPoolProjection

namespace HoiminOracle.CancellationPool

open CancellationGate (Stage)

def outcome (published : Bool) : Stage :=
  if published then .cancelled else .attempted

def resolve (s : State) (ids : List Nat) : State :=
  { s with task := fun i => if i ∈ ids then outcome s.published else s.task i }

theorem resolve_cons (s : State) (i : Nat) (ids : List Nat) :
    resolve { s with task := update s.task i (outcome s.published) } ids =
      resolve s (i :: ids) := by
  unfold resolve
  congr 1
  funext j
  simp [update]
  grind

-- Exactly the distinct, queued tasks can be polled in a batch.
-- No fixed order, finite worker bound or fairness premise is needed.
theorem batch (s t : State) (free : s.owner = none) (ids : List Nat) :
    run s (ids.map Action.spawn) = some t ↔
      ids.Nodup ∧ (∀ i ∈ ids, s.task i = .queued) ∧ t = resolve s ids := by
  induction ids generalizing s with
  | nil => simp [run, resolve, eq_comm]
  | cons i ids ih =>
    by_cases queued : s.task i = .queued
    · let u := { s with task := update s.task i (outcome s.published) }
      have single : step s (.spawn i) = some u := by simp [step, free, queued, u, outcome]
      have remaining : (∀ j ∈ ids, u.task j = .queued) ↔
          i ∉ ids ∧ ∀ j ∈ ids, s.task j = .queued := by
        have ne : outcome s.published ≠ .queued := by cases s.published <;> decide
        simp only [u, update]
        grind
      have eq : resolve u ids = resolve s (i :: ids) := resolve_cons ..
      simp only [List.map_cons, run, single, Option.bind_some, ih u free, remaining, eq]
      simp [queued, List.nodup_cons]
      grind
    · simp [run, step, free, queued]

theorem order_independent (s : State) (free : s.owner = none) {xs ys : List Nat}
    (order : xs.Perm ys) :
    run s (xs.map Action.spawn) = run s (ys.map Action.spawn) := by
  have eq : resolve s xs = resolve s ys := by
    unfold resolve
    congr 1
    funext i
    simp [order.mem_iff]
  have same : ∀ t, run s (xs.map Action.spawn) = some t ↔
      run s (ys.map Action.spawn) = some t := by
    intro t
    simp only [batch s t free, order.nodup_iff, order.mem_iff, eq]
  cases a : run s (xs.map Action.spawn) with
  | some t => exact ((same t).mp a).symm
  | none =>
    cases b : run s (ys.map Action.spawn) with
    | none => rfl
    | some t => exact a.symm.trans ((same t).mpr b)

theorem after_publication {s : State} {past : List Action}
    (before : run {} past = some s) (pub : s.published = true)
    (ids : List Nat) (unique : ids.Nodup) (waiting : ∀ i ∈ ids, s.task i = .queued) :
    ∃ t, run s (ids.map Action.spawn) = some t ∧
      ∀ i, t.task i = if i ∈ ids then .cancelled else s.task i := by
  have free : s.owner = none := by
    cases h : s.owner with
    | none => rfl
    | some i =>
      obtain ⟨lock, valid, _⟩ := reachable before i
      exact absurd ((lock i).mpr h) (valid.2 pub)
  exact ⟨resolve s ids, (batch s _ free ids).mpr ⟨unique, waiting, rfl⟩,
    fun i => by simp [resolve, outcome, pub]⟩

theorem run_append (s : State) (xs ys : List Action) :
    run s (xs ++ ys) = (run s xs).bind (fun u => run u ys) := by
  induction xs generalizing s with
  | nil => rfl
  | cons a rest ih => simp [run, ih, Option.bind_assoc]

-- Crossing publication can change a task's outcome. Within each
-- group IDs may be scheduled in any order. Unlisted tasks are untouched.
theorem partition (s : State) (free : s.owner = none) (live : s.published = false)
    (caller : Nat) (recorded : caller ∈ s.pending) (early late : List Nat)
    (unique : early.Nodup) (unique' : late.Nodup)
    (separate : ∀ i ∈ late, i ∉ early)
    (waiting : ∀ i ∈ early ++ late, s.task i = .queued) :
    ∃ t, run s (early.map Action.spawn ++ .publish caller :: late.map Action.spawn) = some t ∧
      t.published = true ∧ t.first = s.first ∧
      ∀ i, t.task i = if i ∈ early then .attempted else
        if i ∈ late then .cancelled else s.task i := by
  let u := resolve s early
  have first : run s (early.map Action.spawn) = some u :=
    (batch s u free early).mpr ⟨unique, fun i h => waiting i (by simp [h]), rfl⟩
  let v := { u with published := true, pending := u.pending.erase caller }
  have middle : step u (.publish caller) = some v := by
    simp [step, u, v, resolve, free, recorded]
  have remaining : ∀ i ∈ late, v.task i = .queued := by
    intro i h
    simpa [v, u, resolve, separate i h] using waiting i (by simp [h])
  have last := (batch v (resolve v late) free late).mpr ⟨unique', remaining, rfl⟩
  refine ⟨resolve v late, ?_, rfl, rfl, ?_⟩
  · rw [run_append, first]
    simpa [run, middle] using last
  · intro i
    by_cases h : i ∈ late
    · simp [resolve, v, u, h, separate i h, outcome]
    · simp [resolve, v, u, h, live, outcome]

end HoiminOracle.CancellationPool
