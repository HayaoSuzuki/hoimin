import HoiminOracle.WorkerSettlementHistory
import HoiminOracle.WorkerSettlementProgress

namespace HoiminOracle.WorkerSettlement.Stream

-- Only successful replies, with no additional stop requests. Every
-- unread body adds a read, a synthetic start and a synthetic finish.
def advance (p : Plan) : Nat → State → Option State
  | 0, s => some s
  | n+1, s => (transition p s .global).bind (advance p n)

def drainCost (p : Plan) (ws : List Team.Worker) : Nat :=
  Team.remaining ws + 3 * (p.total - ws.length)

def stopCost (p : Plan) (s : State) (cause : Team.Cause) : Nat :=
  Team.stopCost p.session s.team cause + 3 * (p.total - s.team.workers.length)

private def pack (p : Plan) (a : Team.State) : State :=
  ⟨List.replicate p.jobs .idle, a⟩

variable {p : Plan} {s t : State} {ws : List Team.Worker} {n : Nat}

private theorem close (p : Plan) (a : Team.State)
    (closed : ws.all Team.Worker.closed = true) (endRead : p.total ≤ ws.length) :
    ∃ last, advance p (Team.finalCost p.session a.exhausted) (pack p (Team.afterDrain a ws)) =
      some last ∧ last.team.mode = .done := by
  have eof := Nat.not_lt.mpr endRead
  rcases a with ⟨_, _, exhausted, _⟩
  rcases p with ⟨session, jobs, total, _, _⟩
  change ¬ ws.length < total at eof
  cases session <;> cases exhausted <;>
    simp [Team.afterDrain, closed, Team.finalCost, advance, transition, follow, pack,
      delegated, Team.transition, eof]

private theorem respond (p : Plan) (a : Team.State) (openWork : ¬ ws.all Team.Worker.closed = true)
    (ready : Team.Ready ws) :
    ∃ ys, transition p (pack p (Team.afterDrain a ws)) .global =
      some (pack p (Team.afterDrain a ys)) ∧ Team.Ready ys ∧ ys.length = ws.length ∧
      drainCost p ws = drainCost p ys + 1 := by
  obtain ⟨ys, ok, valid, size, less⟩ := Team.respond_drain p.session a ready openWork
  refine ⟨ys, ?_, valid, size, by unfold drainCost; omega⟩
  have mode : (Team.afterDrain a ws).mode = .draining := by
    simp only [Team.afterDrain, ite_eq_right openWork]
  simp only [transition, follow, pack, mode, beq_self_eq_true, ite_true]
  cases head : (Team.queue ws).head? with
  | none => simp [Team.respond, Team.afterDrain, openWork, head] at ok
  | some id =>
    have ran : Team.transition p.session (Team.afterDrain a ws) (.drain id) =
        some (Team.afterDrain a ys) := by
      simp only [Team.respond, mode, beq_self_eq_true, ite_true] at ok
      change ((Team.queue ws).head?.bind _) = _ at ok
      simpa only [head, Option.bind_some] using ok
    have workers : (Team.afterDrain a ws).workers = ws := rfl
    simp [delegated, ran, workers, head]

private theorem refill (p : Plan) (a : Team.State) (more : ws.length < p.total)
    (reading : a.exhausted = false) (closed : ws.all Team.Worker.closed = true)
    (ready : Team.Ready ws) :
    ∃ ys, transition p (pack p (Team.afterDrain a ws)) .global =
      some (pack p (Team.afterDrain a ys)) ∧ Team.Ready ys ∧ ys.length = ws.length + 1 ∧
      drainCost p ws = drainCost p ys + 1 := by
  let new : Team.Worker := { phase := .drainStart }
  refine ⟨ws ++ [new], ?_, ?_, by simp, ?_⟩
  · simp [transition, pack, Team.afterDrain, closed, reading, follow, more, new, Team.Worker.closed]
  · intro w member
    rcases List.mem_append.mp member with old | fresh
    · exact ready w old
    · simp at fresh
      subst w
      exact Or.inr (by decide)
  · have added : Team.remaining (ws ++ [new]) = Team.remaining ws + 2 := by
      simp [Team.remaining, new, Team.outputCost]
    simp only [drainCost, added, List.length_append, List.length_cons, List.length_nil]
    omega

private theorem finish (p : Plan) (a : Team.State) (ready : Team.Ready ws)
    (cursor : ws.length < p.total → a.exhausted = false) :
    ∃ last, advance p (Team.finalCost p.session a.exhausted + drainCost p ws)
      (pack p (Team.afterDrain a ws)) = some last ∧ last.team.mode = .done := by
  generalize cost : drainCost p ws = n
  induction n generalizing ws with
  | zero =>
    by_cases closed : ws.all Team.Worker.closed = true
    · exact close p a closed (by unfold drainCost at cost; omega)
    obtain ⟨_, _, _, _, less⟩ := respond p a closed ready
    omega
  | succ n ih =>
    rw [Nat.add_succ, advance]
    by_cases closed : ws.all Team.Worker.closed = true
    · have more : ws.length < p.total := by
        have := Team.closed_zero closed
        unfold drainCost at cost
        omega
      obtain ⟨ys, reply, valid, _, less⟩ := refill p a more (cursor more) closed ready
      rw [reply]
      exact ih valid (fun _ => cursor more) (by omega)
    · obtain ⟨ys, reply, valid, size, less⟩ := respond p a closed ready
      rw [reply]
      exact ih valid (by rw [size]; exact cursor) (by omega)

theorem finish_stop (path : Reached p s) (active : s.team.mode = .active)
    (cause : Team.Cause) :
    ∃ first last, transition p s (.stop cause) = some first ∧
      advance p (stopCost p s cause) first = some last ∧ last.team.mode = .done := by
  let marked := { s.team with cause := some cause }
  let ws := s.team.workers.map (Team.Worker.withdraw p.session)
  have size : ws.length = s.team.workers.length := List.length_map _
  have cursor : ws.length < p.total → marked.exhausted = false :=
    fun lt => (path.accounting.unread (size ▸ lt)).1
  obtain ⟨last, run, done⟩ := finish p marked (Team.withdrawn_ready p.session s.team.workers) cursor
  have cost : stopCost p s cause = Team.finalCost p.session marked.exhausted + drainCost p ws +
      (if cause == .disk then 1 else 0) := by
    unfold stopCost Team.stopCost drainCost
    rw [size]
    change Team.finalCost p.session marked.exhausted + Team.remaining ws + _ + _ = _
    omega
  rw [cost]
  rcases s with ⟨slots, workers, mode, exhausted, previous⟩
  cases active
  cases cause <;> exact ⟨_, last, rfl, run, done⟩

theorem advance_continuation {first : State} (path : Continuation p first s)
    (ran : advance p n s = some t) : Continuation p first t := by
  induction n generalizing s with
  | zero => cases ran; exact path
  | succ n ih =>
    cases step : transition p s .global with
    | none => simp [advance, step] at ran
    | some next => exact ih (path.next step) (by simpa [advance, step] using ran)

theorem advance_reached (path : Reached p s) (ran : advance p n s = some t) :
    Reached p t :=
  ((advance_continuation .here ran).history path).1

theorem bounded_shutdown (path : Reached p s) (active : s.team.mode = .active)
    (cause : Team.Cause) :
    ∃ first last, transition p s (.stop cause) = some first ∧
      advance p (stopCost p s cause) first = some last ∧
      stopCost p s cause ≤ 3 * p.total + 6 ∧ last.team.mode = .done ∧
      last.team.workers.length = p.total ∧
      ∀ w ∈ last.team.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
        w.log.counts.length = 1 := by
  obtain ⟨first, last, stop, run, done⟩ := finish_stop path active cause
  refine ⟨first, last, stop, run, ?_, done, complete (advance_reached (path.next stop) run) done⟩
  have loaded := path.accounting.bound
  have limit := Team.cost_bound p.session s.team cause
  unfold stopCost
  omega

theorem stop_preserves_results (path : Reached p s) (active : s.team.mode = .active)
    (cause : Team.Cause) :
    ∃ first last, transition p s (.stop cause) = some first ∧
      advance p (stopCost p s cause) first = some last ∧ last.team.mode = .done ∧
      ∀ (i : Nat) (w : Team.Worker) (o : Outcome), s.team.workers[i]? = some w →
        o ∈ w.log.executions → ∃ v : Team.Worker, last.team.workers[i]? = some v ∧
          v.log.counts = [o.status] ∧ v.log.finishes = [o.status] := by
  obtain ⟨first, last, stop, run, done⟩ := finish_stop path active cause
  have steps := advance_continuation (Continuation.here.next stop) run
  exact ⟨first, last, stop, run, done, fun _ _ _ found accepted =>
    result_survives_reuse path found accepted steps done⟩

end HoiminOracle.WorkerSettlement.Stream
