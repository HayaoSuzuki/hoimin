import HoiminOracle.ChildLifecycleProofs

namespace HoiminOracle.ChildLifecycle

-- Recover the milestones independently from the input stream. In
-- particular no phase, guard, or completion flag is read during replay.
inductive Mark where
  | releaseToken | releaseExternal | watch | selected (w : Winner)
  | process (reaped : Bool) | output (clean : Bool) | done
  deriving Repr, DecidableEq

def Phase.history : Phase → List Mark
  | .attaching => []
  | .outer => [.releaseToken]
  | .attached => [.releaseToken, .releaseExternal]
  | .watching => [.releaseToken, .releaseExternal, .watch]
  | .selected w => [.releaseToken, .releaseExternal, .watch, .selected w]
  | .output w r => [.releaseToken, .releaseExternal, .watch, .selected w, .process r]
  | .joined w r c => [.releaseToken, .releaseExternal, .watch, .selected w, .process r, .output c]
  | .settled w r c =>
    [.releaseToken, .releaseExternal, .watch, .selected w, .process r, .output c, .done]

def record (token : SharedAdmission.Signal) : Change → List Mark
  | .releaseToken => [.releaseToken]
  | .releaseExternal => [.releaseExternal]
  | .watch => [.watch]
  | .poll r => ((choose token r).map Mark.selected).toList
  | .finishProcess r => [.process r]
  | .finishOutput c => [.output c]
  | .finishTask => [.done]

def update (token : SharedAdmission.Signal) : SharedAdmission.Action → SharedAdmission.Signal
  | .request .token => .waiting
  | .publish .token => .set
  | _ => token

def trace (token : SharedAdmission.Signal) : List Event → List Mark
  | [] => []
  | .detach :: rest => trace token rest
  | .shared a :: rest => trace (update token a) rest
  | .child c :: rest => record token c ++ trace token rest

private theorem record_change {token : SharedAdmission.Signal} {p q : Phase} {c : Change}
    (ok : next token p c = some q) : p.history ++ record token c = q.history := by
  cases p <;> cases c <;> simp [next] at ok
  all_goals subst q; try rfl
  rename_i r
  cases h : choose token r <;> simp [h, record, Phase.history]

variable {d i : Nat} {s t : State} {events : List Event} {actions : List SharedAdmission.Action}

private theorem update_token {g h : SharedAdmission.State} {a : SharedAdmission.Action}
    (ok : SharedAdmission.step d g a = some h) : update g.token a = h.token := by
  cases a with
  | advance n => simp [SharedAdmission.step] at ok; subst h; rfl
  | request channel | publish channel =>
    cases channel <;> simp [SharedAdmission.step] at ok <;> obtain ⟨_, rfl⟩ := ok <;> rfl
  | read j p =>
    simp only [SharedAdmission.step, SharedAdmission.read] at ok
    split at ok
    · contradiction
    cases p <;> simp only at ok
    all_goals split at ok <;> try split at ok
    all_goals first | contradiction | obtain rfl := Option.some.inj ok; rfl

theorem trace_exact (ok : run d s events = some t) :
    s.phase.history ++ trace s.gates.token events = t.phase.history := by
  induction events generalizing s with
  | nil => obtain rfl := Option.some.inj ok; simp [trace]
  | cons e rest ih =>
    obtain ⟨u, head, tail⟩ := Option.bind_eq_some_iff.mp ok
    have h := ih tail
    cases e with
    | detach => obtain rfl := Option.some.inj head; exact h
    | shared a =>
      simp only [step] at head
      split at head
      · contradiction
      obtain ⟨_, advance, rfl⟩ := Option.map_eq_some_iff.mp head
      simpa [trace, update_token advance] using h
    | child c =>
      obtain ⟨_, move, rfl⟩ := Option.map_eq_some_iff.mp head
      rw [trace, ← List.append_assoc, record_change move]
      exact h

private theorem last_spawn {g h : SharedAdmission.State}
    (ok : SharedAdmission.run d g (actions ++ [.read i .spawn]) = some h) :
    h.task i = .done .spawn ∧ h.owner = .free ∧
    ∃ prior, SharedAdmission.run d g actions = some prior ∧
      prior.task i = .next .spawn ∧ prior.owner = .both i ∧
      h.token = prior.token ∧ h.external = prior.external := by
  induction actions generalizing g with
  | nil =>
    simp [SharedAdmission.run, SharedAdmission.step, SharedAdmission.read] at ok
    obtain ⟨cursor, lock, rfl⟩ := ok
    simp [SharedAdmission.put, SharedAdmission.run, cursor, lock]
  | cons a rest ih =>
    obtain ⟨u, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨done, free, prior, reached, holds⟩ := ih tail
    exact ⟨done, free, prior, by simpa [SharedAdmission.run, first] using reached, holds⟩

-- Even if time advanced after the final clock check, the admission
-- observations must authorize this child and both flags must be clear.
theorem authorized (started : start d i actions = some s) :
    s.gates.token ≠ .set ∧ s.gates.external ≠ .set ∧
    ∃ samples, SharedAdmission.replay d i {} {} (actions ++ [.read i .spawn]) = some samples ∧
      samples.outcome d = .spawn := by
  obtain ⟨g, full, init⟩ := Option.bind_eq_some_iff.mp started
  obtain rfl := Option.some.inj init
  obtain ⟨done, _, prior, reached, _, owner, token, external⟩ := last_spawn full
  have live := (SharedAdmission.reachable reached i).2.2.2 owner
  refine ⟨?_, ?_, SharedAdmission.single_worker full done⟩
  · exact fun h => live.2 (token.symm.trans h)
  · exact fun h => live.1 (external.symm.trans h)

theorem settled_history (started : start d i actions = some s) (ok : run d s events = some t)
    {w : Winner} {r c : Bool} (done : t.phase = .settled w r c) :
    trace s.gates.token events =
      [.releaseToken, .releaseExternal, .watch, .selected w, .process r, .output c, .done] ∧
    t.report = (r, c) := by
  obtain ⟨_, _, init⟩ := Option.bind_eq_some_iff.mp started
  obtain rfl := Option.some.inj init
  constructor
  · simpa [Phase.history, done] using trace_exact ok
  · simp [State.report, done, Phase.guards, Phase.evidence]

end HoiminOracle.ChildLifecycle
