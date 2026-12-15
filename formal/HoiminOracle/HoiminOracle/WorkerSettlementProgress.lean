import HoiminOracle.WorkerSettlementTeamProofs

namespace HoiminOracle.WorkerSettlement.Team

-- After a stop, acknowledge the currently requested output or global
-- effect. This schedule assumes no further interrupts or failures.
def respond (session : Bool) (s : State) : Option State := do
  if s.mode == .draining then
    let n ← (queue s.workers).head?
    transition session s (.drain n)
  else transition session s .global

def advance (session : Bool) : Nat → State → Option State
  | 0, s => some s
  | n+1, s => (respond session s).bind (advance session n)

def outputCost (w : Worker) : Nat :=
  match w.phase with
  | .drainStart | .reuseStart .. => 2
  | .drainFinish _ | .reuseFinish .. => 1
  | _ => 0

def remaining (ws : List Worker) := (ws.map outputCost).sum

def Ready (ws : List Worker) : Prop :=
  ∀ w ∈ ws, w.closed = true ∨ outputCost w > 0

variable {ws : List Worker} {n : Nat} {w : Worker}

theorem withdrawn_ready (session : Bool) (ws : List Worker) :
    Ready (ws.map (Worker.withdraw session)) := by
  intro _ h
  obtain ⟨x, _, rfl⟩ := List.mem_map.mp h
  cases kind : x.phase <;> simp [Worker.withdraw, kind, stop, Worker.closed, outputCost]

private theorem head_open (openWork : ¬ ws.all Worker.closed = true) :
    ∃ n w, (queue ws).head? = some n ∧ ws[n]? = some w ∧ w.closed = false := by
  cases eq : queue ws with
  | nil =>
    exfalso
    apply openWork
    apply List.all_eq_true.mpr
    intro x member
    obtain ⟨i, bound, rfl⟩ := List.mem_iff_getElem.mp member
    apply Classical.byContradiction
    intro unclosed
    have hit : i ∈ queue ws := List.mem_filter.mpr
      ⟨List.mem_range.mpr bound, by simp [bound, unclosed]⟩
    simp [eq] at hit
  | cons i tail =>
    have hit : i ∈ queue ws := by simp [eq]
    obtain ⟨x, found, openSlot⟩ := (Option.any_eq_true _ _).mp (List.mem_filter.mp hit).2
    exact ⟨i, x, rfl, found, by simpa using openSlot⟩

private theorem drain_one (session : Bool) (w : Worker) (positive : outputCost w > 0) :
    ∃ c, step session w.phase .drain = some c ∧
      let x : Worker := ⟨c.phase, w.log.append c.delta⟩
      (x.closed = true ∨ outputCost x > 0) ∧ outputCost w = outputCost x + 1 := by
  cases kind : w.phase
  case' drainFinish r => cases r
  all_goals simp [kind, outputCost, step, Worker.closed] at positive ⊢

private theorem update_cost (session : Bool) (ready : Ready ws)
    (found : ws[n]? = some w) (unclosed : w.closed = false) :
    ∃ next, update session .drain ws n = some next ∧ Ready next ∧ next.length = ws.length ∧
      remaining ws = remaining next + 1 := by
  induction ws generalizing n with
  | nil => simp at found
  | cons x xs ih =>
    have tail : Ready xs := fun y mem => ready y (List.mem_cons_of_mem _ mem)
    have head := ready x (by simp)
    cases n with
    | zero =>
      simp at found
      subst x
      obtain ⟨c, ran, valid, less⟩ := drain_one session w (head.resolve_left (by simp [unclosed]))
      refine ⟨⟨c.phase, w.log.append c.delta⟩ :: xs, by simp [update, ran], ?_, rfl, ?_⟩
      · intro y mem
        rcases List.mem_cons.mp mem with rfl | h
        · exact valid
        · exact tail y h
      · simp only [remaining, List.map_cons, List.sum_cons, less]
        omega
    | succ n =>
      obtain ⟨ys, ran, valid, size, less⟩ := ih tail (by simpa using found : xs[n]? = some w)
      refine ⟨x :: ys, by simp [update, ran], ?_, by simp [size], ?_⟩
      · intro y mem
        rcases List.mem_cons.mp mem with rfl | h
        · exact head
        · exact valid y h
      · simp only [remaining, List.map_cons, List.sum_cons] at less ⊢
        omega

-- EOF if needed, then verification, cleanup, reporting and session close.
def finalCost (session exhausted : Bool) : Nat :=
  (if session then 4 else 3) + (if exhausted then 0 else 1)

private theorem finish_closed (session : Bool) (s : State)
    (closed : ws.all Worker.closed = true) :
    ∃ t, advance session (finalCost session s.exhausted) (afterDrain s ws) = some t ∧
      t.mode = .done := by
  rcases s with ⟨_, _, exhausted, _⟩
  cases session <;> cases exhausted <;> simp only [afterDrain, if_pos closed] <;>
    exact ⟨_, rfl, rfl⟩

theorem respond_drain (session : Bool) (s : State) (ready : Ready ws)
    (openWork : ¬ ws.all Worker.closed = true) :
    ∃ ys, respond session (afterDrain s ws) = some (afterDrain s ys) ∧
      Ready ys ∧ ys.length = ws.length ∧ remaining ws = remaining ys + 1 := by
  obtain ⟨n, w, head, found, unclosed⟩ := head_open openWork
  obtain ⟨ys, ran, valid, size, less⟩ := update_cost session ready found unclosed
  refine ⟨ys, ?_, valid, size, less⟩
  simp only [respond, afterDrain, if_neg openWork]
  simp [transition, head, guard, ran, afterDrain]

theorem closed_zero (closed : ws.all Worker.closed = true) : remaining ws = 0 := by
  induction ws with
  | nil => rfl
  | cons x xs ih =>
    obtain ⟨done, rest⟩ := Bool.and_eq_true_iff.mp closed
    have zero : outputCost x = 0 := by
      cases kind : x.phase <;> simp [Worker.closed, outputCost, kind] at done ⊢
    change outputCost x + remaining xs = 0
    rw [zero, ih rest]

private theorem finish_drain (session : Bool) (s : State) (ready : Ready ws) :
    ∃ t, advance session (finalCost session s.exhausted + remaining ws) (afterDrain s ws) =
      some t ∧ t.mode = .done := by
  generalize cost : remaining ws = n
  induction n generalizing ws with
  | zero =>
    by_cases closed : ws.all Worker.closed = true
    · exact finish_closed session s closed
    obtain ⟨_, _, _, _, less⟩ := respond_drain session s ready closed
    omega
  | succ n ih =>
    by_cases closed : ws.all Worker.closed = true
    · have := closed_zero closed
      omega
    obtain ⟨ys, reply, valid, _, less⟩ := respond_drain session s ready closed
    rw [Nat.add_succ, advance, reply]
    exact ih valid (by omega)

def stopCost (session : Bool) (s : State) (cause : Cause) : Nat :=
  finalCost session s.exhausted + remaining (s.workers.map (Worker.withdraw session)) +
    (if cause == .disk then 1 else 0)

private theorem remaining_bound (xs : List Worker) : remaining xs ≤ 2 * xs.length := by
  induction xs with
  | nil => exact Nat.le_refl 0
  | cons x xs ih =>
    have bound : outputCost x ≤ 2 := by cases h : x.phase <;> simp [outputCost, h]
    change outputCost x + remaining xs ≤ 2 * (xs.length + 1)
    omega

theorem cost_bound (session : Bool) (s : State) (cause : Cause) :
    stopCost session s cause ≤ 2 * s.workers.length + 6 := by
  have limit := remaining_bound (s.workers.map (Worker.withdraw session))
  rw [List.length_map] at limit
  unfold stopCost finalCost
  repeat' split
  all_goals omega

theorem finish_stop (session : Bool) (s : State) (active : s.mode = .active) (cause : Cause) :
    ∃ first last, transition session s (.stop cause) = some first ∧
      advance session (stopCost session s cause) first = some last ∧ last.mode = .done := by
  let marked := { s with cause := some cause }
  obtain ⟨last, run, done⟩ := finish_drain session marked (withdrawn_ready session s.workers)
  rcases s with ⟨workers, mode, exhausted, previous⟩
  cases active
  cases cause <;> exact ⟨_, last, rfl, run, done⟩

theorem advance_reached {session : Bool} {jobs : Nat} {s t : State}
    (path : Reached session jobs s) (ok : advance session n s = some t) :
    Reached session jobs t := by
  induction n generalizing s with
  | zero =>
    cases ok
    exact path
  | succ n ih =>
    cases step : respond session s with
    | none => simp [advance, step] at ok
    | some next =>
      apply ih (s := next) _ (by simpa [advance, step] using ok)
      unfold respond at step
      split at step
      · cases head : (queue s.workers).head? with
        | none => simp [head] at step
        | some i => exact path.next (cmd := .drain i) (by simpa [head] using step)
      · exact path.next step

theorem bounded_shutdown {session : Bool} {jobs : Nat} {s : State}
    (path : Reached session jobs s) (active : s.mode = .active) (cause : Cause) :
    ∃ first last, transition session s (.stop cause) = some first ∧
      advance session (stopCost session s cause) first = some last ∧
      stopCost session s cause ≤ 2 * jobs + 6 ∧ last.mode = .done ∧
      last.workers.length = jobs ∧
      ∀ w ∈ last.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
        w.log.counts.length = 1 := by
  obtain ⟨first, last, stop, run, done⟩ := finish_stop session s active cause
  have final := advance_reached (path.next stop) run
  exact ⟨first, last, stop, run, path.invariant.size ▸ cost_bound session s cause,
    done, final.invariant.size, final_counts final (by rw [done]; rfl)⟩

end HoiminOracle.WorkerSettlement.Team
