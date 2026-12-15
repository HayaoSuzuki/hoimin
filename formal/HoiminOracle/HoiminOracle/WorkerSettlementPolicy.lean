import HoiminOracle.WorkerSettlementHistory

namespace HoiminOracle.WorkerSettlement.Stream

-- Candidates beyond the limit may only receive NotRun output. The
-- same phases are used for a stopped candidate that was never started.
def Skipped (phase : Phase) : Prop :=
  phase = .drainStart ∨ phase = .drainFinish .notRun ∨ phase = .settled .notRun

def Conforms (p : Plan) (id : Nat) (w : Team.Worker) : Prop :=
  (p.admitted id = false → Skipped w.phase) ∧
  ∀ h ∈ w.log.hits, p.cached id = some h

def Policy (p : Plan) (ws : List Team.Worker) : Prop :=
  ∀ (id : Nat) (w : Team.Worker), ws[id]? = some w → Conforms p id w

variable {p : Plan} {s t : State} {ws ys : List Team.Worker}
  {w : Team.Worker} {i id : Nat} {o : Outcome}

private theorem skipped_step {session : Bool} {phase : Phase} {e : WorkerSettlement.Input}
    {c : Change} (skipped : Skipped phase) (ran : step session phase e = some c) :
    Skipped c.phase := by
  rcases skipped with rfl | rfl | rfl <;> cases e <;> cases ran <;> simp [Skipped, stop]

private theorem Policy.advance (h : Policy p ws) (size : ys.length = ws.length)
    (advance : Team.Advances p.session ws ys) : Policy p ys := by
  intro k y found
  have bound := (List.getElem?_eq_some_iff.mp found).choose
  have valid : k < ws.length := size ▸ bound
  have before := List.getElem?_eq_getElem valid
  obtain ⟨v, eq, change⟩ := advance k _ before
  rw [found] at eq
  cases eq
  have source := h k _ before
  rcases change with rfl | ⟨e, c, ran, rfl⟩
  · exact source
  · refine ⟨fun capped => skipped_step (source.1 capped) ran, ?_⟩
    simpa [Journal.append, Lifecycle.no_new_seed ran] using source.2

private theorem Policy.push (h : Policy p ws) (valid : Conforms p ws.length w) :
    Policy p (ws ++ [w]) := by
  intro k v found
  by_cases bound : k < ws.length
  · rw [List.getElem?_append_left bound] at found
    exact h k v found
  · have limit := (List.getElem?_eq_some_iff.mp found).choose
    simp at limit
    have eq : k = ws.length := by omega
    subst k
    simp at found
    subst v
    exact valid

private theorem resolve_policy (h : Policy p s.team.workers)
    (ok : resolve p s i id = some t) : Policy p t.team.workers := by
  unfold resolve at ok
  dsimp only at ok
  split at ok
  · cases ok
    exact h
  · rename_i hit cached
    split at ok
    · cases ok
      intro k w found
      simp only [resume, List.getElem?_set] at found
      split at found
      · rename_i eq
        subst k
        split at found <;> cases found
        have admitted := ((cached_iff p id hit).mp cached).2.1
        simp [Conforms, admitted, seed, cached]
      · exact h k w found
    · contradiction

private theorem reply_policy (path : Reached p s) (h : Policy p s.team.workers)
    (ok : reply p s i o = some t) : Policy p t.team.workers := by
  unfold reply at ok
  split at ok
  · cases ok
    unfold load
    dsimp only
    split
    · apply h.push
      unfold Plan.fresh
      split <;> simp_all [Conforms, Skipped]
    · exact h
  · exact resolve_policy h ok
  · simp only [work, bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, ran, _, _, eq⟩ := ok
    cases eq
    exact h.advance (Team.update_valid path.accounting.journals.localPaths ran).1
      (Team.Advances.update ran)
  · contradiction

private theorem delegated_policy {cmd : Team.Command} (path : Reached p s)
    (h : Policy p s.team.workers) (ok : delegated p s cmd = some t) : Policy p t.team.workers := by
  simp only [delegated, bind, Option.bind_eq_some_iff] at ok
  obtain ⟨_, ran, eq⟩ := ok
  cases eq
  exact h.advance (Team.preserved_step path.accounting.journals ran).size (Team.Advances.team ran)

theorem Reached.policy (path : Reached p s) : Policy p s.team.workers := by
  induction path with
  | start => simp [initial, Policy]
  | @next prev next cmd before ok ih =>
    cases cmd <;> simp only [transition] at ok
    · split at ok
      · exact reply_policy before ih ok
      · contradiction
    · split at ok
      · exact delegated_policy before ih ok
      · contradiction
    · unfold follow at ok
      dsimp only at ok
      split at ok
      · cases ok
        exact ih.push (by simp [Conforms, Skipped])
      · split at ok
        · simp only [bind, Option.bind_eq_some_iff] at ok
          obtain ⟨_, _, ran⟩ := ok
          exact delegated_policy before ih ran
        · exact delegated_policy before ih ok

theorem capped_candidate {limit : Nat} (path : Reached p s)
    (cap : p.maxMutants = some limit) (beyond : limit ≤ id)
    (found : s.team.workers[id]? = some w) :
    p.lookup id = false ∧ w.log.hits = [] ∧ w.log.executions = [] ∧ w.log.saves = [] ∧
      (s.team.mode = .done →
        w.log.counts = [.notRun] ∧ w.log.finishes = [.notRun]) := by
  have capped : p.admitted id = false := by simp [Plan.admitted, cap, Nat.not_lt.mpr beyond]
  have localPath := path.accounting.journals.localPaths w (List.mem_of_getElem? found)
  have skipped := (path.policy id w found).1 capped
  refine ⟨by simp [Plan.lookup, capped], ?_⟩
  have summary := fun done => (complete path done).2 w (List.mem_of_getElem? found)
  rw [localPath.invariant.2] at summary ⊢
  rcases skipped with phase | phase | phase <;>
    simp [phase, Phase.expected] at summary ⊢ <;> grind

-- The seed belongs to this exact position and matches a conclusive row.
-- Reuse never contributes an execution or a new persistent write.
theorem hit_source {h : Hit} (path : Reached p s) (found : s.team.workers[id]? = some w)
    (accepted : h ∈ w.log.hits) :
    p.session = true ∧ p.admitted id = true ∧ p.stored[id]?.join = some h.status ∧
      w.log.executions = [] ∧ w.log.saves = [] := by
  obtain ⟨session, admitted, stored⟩ := (cached_iff p id h).mp ((path.policy id w found).2 h accepted)
  have localPath := path.accounting.journals.localPaths w (List.mem_of_getElem? found)
  obtain ⟨_, _, executions, saves, _⟩ := hit_preserved localPath h accepted
  exact ⟨session, admitted, stored, executions, saves⟩

theorem hit_survives {h : Hit} (before : Reached p s)
    (found : s.team.workers[id]? = some w) (accepted : h ∈ w.log.hits)
    (steps : Continuation p s t) (done : t.team.mode = .done) :
    ∃ v : Team.Worker, t.team.workers[id]? = some v ∧
      v.log.hits = [h] ∧ v.log.executions = [] ∧ v.log.saves = [] ∧
      v.log.counts = [h.status] ∧ v.log.finishes = [h.status] := by
  obtain ⟨last, history⟩ := steps.history before
  obtain ⟨v, delta, atEnd, logged⟩ := history id w found
  have member := List.mem_of_getElem? atEnd
  have localPath := last.accounting.journals.localPaths v member
  obtain ⟨_, hits, executions, saves, result⟩ :=
    hit_preserved localPath h (by simp [logged, Journal.append, accepted])
  refine ⟨v, atEnd, hits, executions, saves, ?_⟩
  rcases result with empty | result
  · have counted := ((complete last done).2 v member).2.2
    simp [empty.1] at counted
  · exact result

theorem candidate_lifecycle (path : Reached p s) (found : s.team.workers[id]? = some w) :
    ∃ es, Lifecycle.replay (ResultLifecycle.State.initial (Lifecycle.setup p.session w.log)) es =
      some (Lifecycle.project p.session w.phase w.log) :=
  Lifecycle.reachable (path.accounting.journals.localPaths w (List.mem_of_getElem? found))

end HoiminOracle.WorkerSettlement.Stream
