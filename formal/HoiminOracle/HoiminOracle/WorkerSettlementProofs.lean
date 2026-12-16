import HoiminOracle.WorkerSettlement

namespace HoiminOracle.WorkerSettlement

variable {session : Bool} {p : Phase} {e : Input} {c : Change} {j : Journal}

private theorem stop_expected (valid : p.valid session) :
    (stop session p).phase.valid session ∧
    (p.expected session).append (stop session p).delta = (stop session p).phase.expected session := by
  cases p
  case' drainFinish r => cases r
  case' settled r => cases r
  all_goals simp [stop, Phase.valid, Phase.expected, Journal.append, executed] at valid ⊢
  all_goals assumption

theorem step_expected (valid : p.valid session) (ran : step session p e = some c) :
    c.phase.valid session ∧ (p.expected session).append c.delta = c.phase.expected session := by
  unfold step at ran
  split at ran
  · cases ran
    exact stop_expected valid
  all_goals
    repeat' split at ran
    all_goals cases ran <;>
      simp [Phase.valid, Phase.expected, Journal.append, executed] at valid ⊢ <;> grind

theorem Path.invariant (path : Path session p j) :
    p.valid session ∧ j = p.expected session := by
  induction path with
  | start => exact ⟨trivial, rfl⟩
  | seeded _ enabled => exact ⟨enabled, rfl⟩
  | next _ ran ih =>
    rw [ih.2]
    exact step_expected ih.1 ran

theorem unique (path : Path session p j) :
    j.starts ≤ 1 ∧ j.executions.length ≤ 1 ∧ j.saves.length ≤ 1 ∧
    j.counts.length ≤ 1 ∧ j.finishes.length ≤ 1 ∧
    (j.finishes ≠ [] → j.starts = 1 ∧ j.finishes = j.counts) := by
  rw [path.invariant.2]
  cases p
  case' drainFinish r => cases r
  case' settled r => cases r
  all_goals simp [Phase.expected, executed] <;> split <;> simp

theorem preserved (path : Path session p j) (o : Outcome) (accepted : o ∈ j.executions)
    (complete : j.finishes ≠ []) :
    j.counts = [o.status] ∧ j.finishes = [o.status] := by
  rw [path.invariant.2] at accepted complete ⊢
  cases p
  case' drainFinish r => cases r
  case' settled r => cases r
  all_goals simp [Phase.expected, executed] at accepted complete ⊢ <;> grind

theorem hit_preserved (path : Path session p j) (h : Hit) (found : h ∈ j.hits) :
    session = true ∧ j.hits = [h] ∧ j.executions = [] ∧ j.saves = [] ∧
      ((j.counts = [] ∧ j.finishes = []) ∨
       (j.counts = [h.status] ∧ j.finishes = [h.status])) := by
  obtain ⟨valid, rfl⟩ := path.invariant
  cases p
  case' drainFinish r => cases r
  case' settled r => cases r
  all_goals simp [Phase.valid, Phase.expected, executed] at valid found ⊢ <;> grind

theorem reuse_iff (stored : Option ResultLifecycle.Status) (hit : Hit) :
    reuse stored = some hit ↔ stored = some hit.status := by
  cases stored with
  | none => simp [reuse]
  | some status => cases status <;> cases hit <;> simp [reuse, Hit.status]

theorem settled {r : Result} (path : Path session (.settled r) j) :
    j.starts = 1 ∧ j.counts = [r.status] ∧ j.finishes = [r.status] ∧
    (j.executions = [] ↔ r = .notRun) := by
  rw [path.invariant.2]
  cases r <;> simp [Phase.expected, executed, Result.status]

theorem stopped_pending_save {o : Outcome} (path : Path session (.persisting o) j) :
    session = true ∧ j.saves = [] ∧ j.counts = [] ∧
    Path session (.drainFinish (.executed o false))
      { starts := 1, executions := [o], counts := [o.status] } := by
  obtain ⟨valid, eq⟩ := path.invariant
  subst j
  exact ⟨valid, rfl, rfl, path.next (e := .stop) (c := stop session (.persisting o)) rfl⟩

end HoiminOracle.WorkerSettlement
