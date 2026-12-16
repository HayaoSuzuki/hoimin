import HoiminOracle.CancellationGate

namespace HoiminOracle.CancellationGate

variable {s t : State} {a : Action} {actions : List Action}

theorem step_first (ok : step s a = some t) :
    t.first = s.first.or (stamp a) := by
  cases a <;> cases f : s.first <;> cases p : s.published <;>
    simp [step, p, ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared] at ok <;>
    obtain ⟨_, rfl⟩ := ok <;> simp [stamp, f]

theorem first_request (ok : run s actions = some t) :
    t.first = s.first.or (actions.findSome? stamp) := by
  induction actions generalizing s with
  | nil =>
    obtain rfl := Option.some.inj ok
    cases s.first <;> simp [List.findSome?]
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    rw [ih tail, step_first first]
    cases s.first <;> cases h : stamp a <;> simp [List.findSome?, h]

theorem valid_step (inv : s.valid) (ok : step s a = some t) : t.valid := by
  rcases inv with ⟨missing, closed⟩
  cases a <;> cases p : s.published <;>
    simp [step, p, ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared] at ok <;>
    obtain ⟨guard, rfl⟩ := ok <;> simp [State.valid] <;> grind

theorem valid_run (inv : s.valid) (ok : run s actions = some t) : t.valid := by
  induction actions generalizing s with
  | nil => exact Option.some.inj ok ▸ inv
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    exact ih (valid_step inv first) tail

theorem from_empty (ok : run {} actions = some t) :
    t.valid ∧ t.first = actions.findSome? stamp := by
  exact ⟨valid_run (by simp [State.valid]) ok, first_request ok⟩

-- With one tracked dispatch at a time, a queued task owns exactly
-- one unconsumed insertion. Only cancellation can leave that gap
-- after the queue drains.
def State.accounted (u : State) : Prop :=
  u.attempts ≤ u.insertions ∧ u.insertions ≤ u.attempts + 1 ∧
  (u.stage = .queued → u.insertions = u.attempts + 1) ∧
  (u.published = false → u.stage ≠ .queued → u.insertions = u.attempts)

theorem account_step (inv : s.valid) (before : s.accounted) (ok : step s a = some t) :
    t.accounted := by
  unfold State.accounted at *
  have free := inv.2
  cases a <;> cases p : s.published <;>
    simp [step, p, ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared] at ok <;>
    obtain ⟨guard, rfl⟩ := ok <;> simp <;> grind

theorem account_run (inv : s.valid) (before : s.accounted) (ok : run s actions = some t) :
    t.accounted := by
  induction actions generalizing s with
  | nil => exact Option.some.inj ok ▸ before
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    exact ih (valid_step inv first) (account_step inv before first) tail

-- Publication freezes both counts. A task already queued can still
-- complete its gate check with a cancellation result.
theorem closed_step (inv : s.valid) (closed : s.published = true) (ok : step s a = some t) :
    t.published = true ∧ t.insertions = s.insertions ∧ t.attempts = s.attempts := by
  have free := inv.2 closed
  cases a <;> simp [step, closed, free, ProcessSpawnCutoff.admit,
    ProcessSpawnCutoff.prepared] at ok <;> obtain ⟨_, rfl⟩ := ok <;> simp <;> assumption

theorem closed_run (inv : s.valid) (closed : s.published = true) (ok : run s actions = some t) :
    t.published = true ∧ t.insertions = s.insertions ∧ t.attempts = s.attempts := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact ⟨closed, rfl, rfl⟩
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨pub, count, attempts⟩ := closed_step inv closed first
    obtain ⟨pub', count', attempts'⟩ := ih (valid_step inv first) pub tail
    exact ⟨pub', count'.trans count, attempts'.trans attempts⟩

theorem held_blocks (held : s.stage = .held) (caller : Nat) :
    step s (.publish caller) = none := by simp [step, held]

theorem queued_refused (queued : s.stage = .queued) (closed : s.published = true) :
    step s .spawn = some { s with stage := .cancelled } := by
  simp [step, queued, closed, ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared]

theorem published_budget (ok : run {} actions = some t) (closed : t.published = true)
    (limit deadline observed grace : Nat) :
    ∃ tick, actions.findSome? stamp = some tick ∧
      t.shutdown limit deadline observed grace =
        some (ShutdownWindow.budget limit .cancel deadline tick grace) := by
  obtain ⟨inv, first⟩ := from_empty ok
  cases f : t.first with
  | none => exact absurd (inv.1 f).2 (by simp [closed])
  | some tick =>
    exact ⟨tick, first.symm.trans f, by simp [State.shutdown, closed, ShutdownWindow.Input.candidate, f]⟩

end HoiminOracle.CancellationGate
