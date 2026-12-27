import HoiminOracle.WorkerSettlementRecoveryInterrupt

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt

-- Only one disk stop can introduce an extra request. Reserve that
-- reply until the first disk diagnostic has been issued.
def Stage.rank : Stage → Nat
  | .drain n _ => n+2
  | .diskDrain n _ => n+3
  | .notice .. => 1
  | .verify .. => 2
  | .diskFinal .. => 3
  | .cleanup _ => 0

def credit (s : State) : Nat := s.stage.rank + (if s.disk then 0 else 1)

-- A stop can replace a diagnostic by verification. If verification
-- fails, its diagnostic can be interrupted again.
def extra (s : State) (e : Event) : Nat :=
  match s.stage, e with
  | .notice .., .stop _ | .drain .., .reply .fail => 1
  | _, _ => 0

variable {s t : State} {es : List Event}

private theorem stop_cost {c : Team.Cause} (ok : step s (.stop c) = some t) :
    credit t ≤ credit s + extra s (.stop c) := by
  rcases s with ⟨stage, disk, cancelled⟩
  cases stage <;> simp [step, interrupt, newDisk] at ok
  all_goals subst t; cases c <;> cases disk <;> simp [extra, credit, Stage.rank]

private theorem reply_cost {e : Input} (ok : step s (.reply e) = some t) :
    1 + credit t ≤ credit s + extra s (.reply e) := by
  rcases s with ⟨stage, disk, cancelled⟩
  cases stage
  case' drain n _ => cases n
  case' diskFinal _ saved => cases saved
  all_goals cases e <;> simp [step, respond] at ok
  all_goals subst t; simp [extra, credit, Stage.rank, outputs] <;> omega

theorem bound (ok : run s es = some t) :
    replies es + credit t ≤ credit s + tally extra s es := by
  induction es generalizing s with
  | nil => cases ok; simp [replies, tally]
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    have tail := ih rest
    simp [tally, first]
    cases e with
    | stop c => have := stop_cost first; rw [replies]; omega
    | reply i => have := reply_cost first; rw [replies]; omega

theorem stream_bound {p : Stream.Plan} {a : Stream.State} {b : Bool}
    {tail : List Late.Event} {prior last : Option Nat} {m : Mode}
    (path : Stream.Reached p a) (active : a.team.mode = .active)
    (ok : run (initial .effect (pending p.session a)) es = some t)
    (clean : t.stage = .cleanup b)
    (later : Late.execute p.session (.cleanup b) prior tail = some (m, last)) :
    replies es + (Late.replies tail).length + rank p.session m ≤
      limit p + (if t.disk then 1 else 0) +
        tally extra (initial .effect (pending p.session a)) es := by
  have capacity := Stream.failure_limit path active
  have left := bound ok
  have right := Late.bound_with_stops later
  rw [no_more_retries (Late.erase later) (by simp [Mode.ordinal])] at right
  have start : credit (initial .effect (pending p.session a)) = pending p.session a + 2 := by
    cases pending p.session a <;> rfl
  rw [start, credit, clean] at left
  simp only [Failure.cost, Team.finalCost, ite_true] at capacity
  simp only [pending, Stage.rank, limit, rank] at left right ⊢
  cases h : p.session <;> cases b <;> cases d : t.disk <;>
    simp [h, d] at capacity left right ⊢ <;> omega

def cycle : List Event := [.stop .deadline, .reply .fail]

-- Without a progress assumption, the number of replies is unbounded
-- even with no candidate output retries and no disk stop.
theorem repeat_verification (n : Nat) :
    let start : State := { stage := .notice .verification false none }
    let es := (List.replicate n cycle).flatten
    run start es = some start ∧ replies es = n ∧ tally extra start es = n := by
  induction n with
  | zero => exact ⟨rfl, rfl, rfl⟩
  | succ n ih =>
    simp only [List.replicate_succ, List.flatten_cons, cycle, List.cons_append, List.nil_append]
    refine ⟨ih.1, ?_, ?_⟩
    · exact (congrArg (1 + ·) ih.2.1).trans (Nat.add_comm _ _)
    · change 1 + (0 + tally extra { stage := .notice .verification false none }
        (List.replicate n cycle).flatten) = _
      rw [ih.2.2]; omega

theorem reachable_cycle (n : Nat) :
    let es := (List.replicate n cycle).flatten
    run (initial .effect 0) (cycle ++ es) = some { stage := .notice .verification false none } ∧
      replies (cycle ++ es) = n + 1 := by
  refine ⟨(repeat_verification n).1, ?_⟩
  exact (congrArg (1 + ·) (repeat_verification n).2.1).trans (Nat.add_comm _ _)

theorem first_read (p : Stream.Plan) (jobs : 0 < p.jobs) (total : 0 < p.total) (n : Nat) :
    let a := Stream.initial p
    Failure.enabled a 0 .effect = true ∧
    ∃ es t, run (initial .effect (pending p.session a)) es = some t ∧
      replies es > n ∧ t.stage = .notice .verification false none := by
  refine ⟨?_, _, _, (reachable_cycle n).1, ?_, rfl⟩
  · have ne : (p.total == 0) = false := by simpa using Nat.ne_of_gt total
    have size : p.jobs = p.jobs - 1 + 1 := by omega
    simp only [Failure.enabled, Failure.pending, Stream.initial, ne]
    rw [size, List.replicate_succ]
    simp [Stream.schedule] <;> rfl
  · exact (reachable_cycle n).2.symm ▸ Nat.lt_succ_self n

end HoiminOracle.WorkerSettlement.Recovery.Interrupt
