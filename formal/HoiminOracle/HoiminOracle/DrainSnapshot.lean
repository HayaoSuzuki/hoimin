import HoiminOracle.DrainAccountingProofs

namespace HoiminOracle.DrainAccounting

variable {xs ys : List Slot} {es : List Event}

-- Stop dispatch before draining. Preparation, output registration and
-- all kinds of destruction may still occur between successive loads.
def Progress (xs ys : List Slot) : Prop :=
  ∃ es, Walk xs es ys ∧ Event.register ∉ es

theorem tasks_zero (slots : List Slot) :
    (total slots).tasks = 0 ↔ (total slots).idle = true := by
  induction slots with
  | nil => decide
  | cons s rest ih =>
    have one : s.cost.tasks = 0 → s.cost.processes = 0 ∧ s.cost.outputs = 0 := by
      cases s <;> simp [Slot.cost]
    simp [Counters.idle] at ih
    simp [Counters.idle, total, merge, Nat.add_eq_zero_iff]
    grind

theorem no_work (quiet : (total xs).tasks = 0) (path : Walk xs es ys)
    (stopped : Event.register ∉ es) : es = [] ∧ ys = xs := by
  cases path with
  | nil => exact ⟨rfl, rfl⟩
  | @cons left right a b e rest zs first tail =>
    rw [focus] at quiet
    have localZero := (Nat.add_eq_zero_iff.mp quiet).1
    have new : e = .register := by
      unfold move at first
      split at first <;> simp_all [Slot.cost]
    exact False.elim (stopped (by simp [new]))

theorem Progress.stable (path : Progress xs ys) (quiet : (total xs).tasks = 0) : ys = xs := by
  obtain ⟨_, walk, stopped⟩ := path
  exact (no_work quiet walk stopped).2

-- Record whether the poll enters the close path as well as both bits.
-- A busy iteration can retry if the budget is still open.
structure Poll where
  settled : Bool
  evidence : Bool × Bool
  deriving DecidableEq, Repr

def sample (life process output reap joined : Counters) : Poll :=
  if life.tasks = 0 ∧ process.processes = 0 ∧ output.outputs = 0 then
    ⟨true, !reap.reapFailed, !joined.joinFailed⟩
  else ⟨false, false, false⟩

theorem ordered_loads {a b c d e : List Slot}
    (ab : Progress a b) (bc : Progress b c) (cd : Progress c d) (de : Progress d e) :
    sample (total a) (total b) (total c) (total d) (total e) =
      ⟨(total a).idle, (total a).report⟩ := by
  by_cases quiet : (total a).tasks = 0
  · obtain rfl := ab.stable quiet
    obtain rfl := bc.stable quiet
    obtain rfl := cd.stable quiet
    obtain rfl := de.stable quiet
    have idle := (tasks_zero _).mp quiet
    have parts := idle
    simp [Counters.idle] at parts
    simp [sample, Counters.report, idle, parts.1.2, parts.2, quiet]
  · have busy : (total a).idle = false := by
      simp [Counters.idle, quiet]
    simp [sample, Counters.report, busy, quiet]

-- Failure stores precede the guard decrement. If a failure is already
-- visible in that interval, the live registration still masks both bits.
theorem mid_drop (x : Counters) (busy : x.processes ≠ 0 ∨ x.outputs ≠ 0) (p q : Bool) :
    ({ x with reapFailed := x.reapFailed || p, joinFailed := x.joinFailed || q } : Counters).report
      = (false, false) := by
  rcases busy with h | h <;> simp [Counters.report, Counters.idle, h]

-- The first load is not a seal. An extra registration between loads can
-- make a positive report stale even with entirely sequential atomics.
theorem new_dispatch :
    Walk [.idle] [.register] [.queued] ∧
    sample (total [.idle]) (total [.queued]) (total [.queued])
      (total [.queued]) (total [.queued]) = ⟨true, true, true⟩ ∧
    (total [.queued]).report = (false, false) := by
  exact ⟨Walk.cons (left := []) (right := []) (a := .idle) (e := .register)
    (b := .queued) rfl (Walk.nil _), rfl, rfl⟩

end HoiminOracle.DrainAccounting
