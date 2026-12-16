import HoiminOracle.ChildLifecycle

namespace HoiminOracle.ChildLifecycle

variable {d i : Nat} {s t : State} {events : List Event} {actions : List SharedAdmission.Action}

theorem project_run (ok : run d s events = some t) :
    SharedAdmission.run d s.gates (project events) = some t.gates := by
  induction events generalizing s with
  | nil => obtain rfl := Option.some.inj ok; rfl
  | cons e rest ih =>
    obtain ⟨u, head, tail⟩ := Option.bind_eq_some_iff.mp ok
    have h := ih tail
    cases e with
    | shared a =>
      simp only [step] at head
      split at head
      · contradiction
      obtain ⟨_, advance, rfl⟩ := Option.map_eq_some_iff.mp head
      simpa [project, SharedAdmission.run, advance] using h
    | child c =>
      obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp head
      exact h
    | detach => obtain rfl := Option.some.inj head; exact h

private theorem append_run {a b : List SharedAdmission.Action} {x y z : SharedAdmission.State}
    (ab : SharedAdmission.run d x a = some y) (bc : SharedAdmission.run d y b = some z) :
    SharedAdmission.run d x (a ++ b) = some z := by
  induction a generalizing x with
  | nil => obtain rfl := Option.some.inj ab; exact bc
  | cons h rest ih =>
    obtain ⟨_, first, tail⟩ := Option.bind_eq_some_iff.mp ab
    simpa [SharedAdmission.run, first] using ih tail

theorem refinement (started : start d i actions = some s) (ok : run d s events = some t) :
    SharedAdmission.run d {} (actions ++ [.read i .spawn] ++ project events) = some t.gates ∧
    t.gates.valid := by
  obtain ⟨_, before, init⟩ := Option.bind_eq_some_iff.mp started
  obtain rfl := Option.some.inj init
  have full := append_run before (project_run ok)
  exact ⟨full, SharedAdmission.reachable full⟩

theorem no_later_spawn (valid : s.gates.valid)
    (published : s.gates.external = .set ∨ s.gates.token = .set)
    (ok : run d s events = some t) (j : Nat) :
    ((project events).map (SharedAdmission.used j)).sum = 0 :=
  SharedAdmission.after_publication valid published (project_run ok) j

theorem both_held (g : SharedAdmission.State) (waiting : Bool) (j : Nat) :
    let a : State := ⟨g, .attaching, waiting⟩
    step d a (.shared (.publish .token)) = none ∧
    step d a (.shared (.publish .external)) = none ∧
    step d a (.shared (.read j .externalLock)) = none := by
  exact ⟨rfl, rfl, rfl⟩

theorem between_releases (g : SharedAdmission.State) (waiting : Bool) (j : Nat)
    (pending : g.token = .waiting) (free : g.owner = .free) :
    let a : State := ⟨g, .outer, waiting⟩
    step d a (.shared (.publish .token)) =
      some { a with gates := { g with token := .set } } ∧
    step d a (.shared (.publish .external)) = none ∧
    step d a (.shared (.read j .externalLock)) = none := by
  refine ⟨?_, rfl, rfl⟩
  simp [step, blocks, Phase.locks, SharedAdmission.step, pending, free, SharedAdmission.Owner.inner]
  decide

theorem priority (token : SharedAdmission.Signal) (r : Ready) :
    (choose token r = some .cancelled ↔ token = .set ∨ r.outputCancel) ∧
    (choose token r = some .timeout ↔ token ≠ .set ∧ !r.outputCancel ∧ r.timer) ∧
    (choose token r = some .exited ↔ token ≠ .set ∧ !r.outputCancel ∧ !r.timer ∧ r.wait) := by
  unfold choose
  split <;> try split <;> try split
  all_goals simp <;> grind

theorem winner_stable {w : Winner} (chosen : s.phase.winner = some w)
    (ok : run d s events = some t) : t.phase.winner = some w := by
  induction events generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact chosen
  | cons e rest ih =>
    obtain ⟨u, head, tail⟩ := Option.bind_eq_some_iff.mp ok
    apply ih _ tail
    cases e with
    | shared a =>
      simp only [step] at head
      split at head
      · contradiction
      obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp head
      exact chosen
    | detach => obtain rfl := Option.some.inj head; exact chosen
    | child c =>
      obtain ⟨p, move, rfl⟩ := Option.map_eq_some_iff.mp head
      change p.winner = some w
      cases h : s.phase <;> simp [h, Phase.winner] at chosen
      all_goals cases c <;> simp [h, next] at move
      all_goals subst p; exact congrArg some chosen

theorem report_ready (state : State) :
    (state.report.1 && state.report.2) =
      ProcessOwnedDrain.drainReady state.request state.phase.evidence.1 state.phase.evidence.2 := by
  cases h : state.phase <;>
    simp [State.report, State.request, h, Phase.guards, Phase.evidence,
      ProcessOwnedDrain.drainReady, ProcessOwnedDrain.active]

theorem detach_trace (state : State) (trace : List Event) :
    run d { state with waiting := false } trace =
      (run d state trace).map fun u => { u with waiting := false } := by
  induction trace generalizing state with
  | nil => rfl
  | cons e rest ih =>
    cases e with
    | detach => simpa [run, step] using ih { state with waiting := false }
    | shared a =>
      by_cases blocked : blocks state.phase a
      · simp [run, step, blocked]
      cases h : SharedAdmission.step d state.gates a with
      | none => simp [run, step, blocked, h]
      | some g => simpa [run, step, blocked, h] using ih { state with gates := g }
    | child c =>
      cases h : next state.gates.token state.phase c with
      | none => simp [run, step, h]
      | some p => simpa [run, step, h] using ih { state with phase := p }

end HoiminOracle.ChildLifecycle
