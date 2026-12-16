import HoiminOracle.CancellationPool

namespace HoiminOracle.CancellationPool

variable {s t : State} {a : Action} {actions : List Action}

theorem lock_step (lock : s.locked) (ok : step s a = some t) : t.locked := by
  intro i
  specialize lock i
  cases a <;> cases pub : s.published <;> simp [step, pub] at ok <;>
    obtain ⟨guard, rfl⟩ := ok <;> simp [update] <;> grind

-- Every caller's timestamps and publication steps are shared. Actions
-- on other effect IDs leave the selected task's view unchanged.
theorem project_step (lock : s.locked) (ok : step s a = some t) (i : Nat) :
    CancellationGate.run (s.view i) (a.project i).toList = some (t.view i) := by
  cases a with
  | record caller tick =>
    simp [step] at ok
    obtain ⟨fresh, rfl⟩ := ok
    simp [Action.project, State.view, CancellationGate.run, CancellationGate.step, fresh]
  | publish caller =>
    simp [step] at ok
    obtain ⟨⟨waiting, free⟩, rfl⟩ := ok
    have openGate : s.task i ≠ .held := by simp [lock i, free]
    simp [Action.project, State.view, CancellationGate.run, CancellationGate.step, waiting, openGate]
  | dispatch id =>
    cases pub : s.published <;> simp [step, pub] at ok <;>
      obtain ⟨⟨_, idle⟩, rfl⟩ := ok <;> by_cases same : i = id
    all_goals first
      | subst i; simp [Action.project, State.view, update, CancellationGate.run,
          CancellationGate.step, pub, idle, inserted]
      | simp [Action.project, State.view, update, same, CancellationGate.run, pub]
  | insert id =>
    simp [step] at ok
    obtain ⟨held, rfl⟩ := ok
    have owned := (lock id).mpr held
    by_cases same : i = id
    · subst i
      simp [Action.project, State.view, update, CancellationGate.run, CancellationGate.step, owned, inserted]
    · simp [Action.project, State.view, update, same, CancellationGate.run]
  | spawn id =>
    simp [step] at ok
    obtain ⟨⟨_, queued⟩, rfl⟩ := ok
    by_cases same : i = id
    · subst i
      cases pub : s.published <;>
        simp [Action.project, State.view, update, CancellationGate.run, CancellationGate.step,
          ProcessSpawnCutoff.admit, ProcessSpawnCutoff.prepared, pub, queued, inserted]
    · simp [Action.project, State.view, update, same, CancellationGate.run]

theorem project_run (lock : s.locked) (ok : run s actions = some t) :
    t.locked ∧ ∀ i, CancellationGate.run (s.view i)
      (actions.filterMap (Action.project i)) = some (t.view i) := by
  induction actions generalizing s with
  | nil =>
    obtain rfl := Option.some.inj ok
    exact ⟨lock, fun _ => rfl⟩
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨finalLock, suffixRun⟩ := ih (lock_step lock first) tail
    refine ⟨finalLock, fun i => ?_⟩
    have projected := project_step lock first i
    cases h : a.project i with
    | none =>
      simp [h, CancellationGate.run] at projected
      simpa [List.filterMap_cons, h, projected] using suffixRun i
    | some event =>
      simp [h, CancellationGate.run] at projected
      simpa [List.filterMap_cons, h, CancellationGate.run, projected] using suffixRun i

theorem reachable (ok : run {} actions = some t) (i : Nat) :
    t.locked ∧ (t.view i).valid ∧ (t.view i).accounted := by
  obtain ⟨lock, histories⟩ := project_run (by simp [State.locked]) ok
  have one : CancellationGate.run {} (actions.filterMap (Action.project i)) = some (t.view i) :=
    histories i
  exact ⟨lock, (CancellationGate.from_empty one).1, CancellationGate.account_run
    (by simp [CancellationGate.State.valid]) (by simp [CancellationGate.State.accounted]) one⟩

theorem closed {past : List Action} (before : run {} past = some s)
    (pub : s.published = true) (ok : run s actions = some t) (i : Nat) :
    t.published = true ∧ inserted (t.task i) = inserted (s.task i) ∧
    (t.task i = .attempted ↔ s.task i = .attempted) := by
  obtain ⟨lock, valid, _⟩ := reachable before i
  have result := CancellationGate.closed_run valid pub ((project_run lock ok).2 i)
  refine ⟨result.1, result.2.1, ?_⟩
  have eq := result.2.2
  simp only [State.view] at eq
  split at eq <;> split at eq <;> simp_all

end HoiminOracle.CancellationPool
