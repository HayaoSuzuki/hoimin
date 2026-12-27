import HoiminOracle.WorkerSettlementRecoveryInterruptScheduler

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler

variable {q : Queue} {s t : State} {ps : List Poll} {es : List Event}

-- An inherited non-disk stop costs an extra reply only if it replaces
-- a notice with verification. Reissuing a pending candidate costs none.
def bonus (q : Queue) (s : State) : Nat :=
  match q with
  | some .cancel | some .deadline => extra s (.stop .cancel)
  | _ => 0

private theorem carry {c : Team.Cause} (ok : step s (.stop c) = some t)
    (unset : s.disk = false) :
    extra s (.stop c) + (if t.disk then 0 else 1) ≤ 1 + bonus (some c) s ∧
    abandoned s (.stop c) = 0 := by
  rcases s with ⟨stage, disk, cancelled⟩
  change disk = false at unset
  subst disk
  cases stage <;> simp [step, interrupt] at ok
  all_goals subst t; cases c <;> simp [bonus, extra, abandoned, discarded]

theorem charges (ok : schedule q s ps = some (t, es)) (unset : s.disk = false) :
    tally extra s es + (if t.disk then 0 else 1) ≤ 1 + bonus q s ∧
      (t.stage.broken = false → tally abandoned s es = 0) := by
  cases q with
  | none =>
    obtain ⟨ran, _, allowed⟩ := projection ok
    simpa [unset, bonus] using Policy.charges ran (allowed rfl)
  | some c =>
    cases ps with
    | nil =>
      cases ok
      simp [tally, unset]
    | cons p ps =>
      simp only [schedule, bind, Option.bind_eq_some_iff, pure, Option.some.injEq, queued] at ok
      obtain ⟨u, first, ⟨v, rest⟩, tail, eq⟩ := ok
      cases eq
      obtain ⟨ran, _, allowed⟩ := projection tail
      obtain ⟨le, keep⟩ := Policy.charges ran (allowed rfl)
      obtain ⟨cost, zero⟩ := carry first unset
      simp [tally, first, zero]
      exact ⟨by omega, keep⟩

theorem intact {p : Stream.Plan} {a : Stream.State} (path : Stream.Reached p a)
    (ok : schedule q (initial .effect (pending p.session a)) ps = some (t, es))
    (clean : t.stage = .cleanup false) :
    let s := initial .effect (pending p.session a)
    ∃ u : Team.State, Failure.advance p.session (tally accepted s es)
      (Failure.start p.session a .effect) = some (.effect u) ∧
      u.workers.map Failure.evidence = a.team.workers.map Failure.evidence ∧
      ∀ w ∈ u.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
        w.log.counts.length = 1 := by
  obtain ⟨u, ran, same, _, done⟩ := journals path (projection ok).1
  exact ⟨u, ran, same, done (by rw [clean]; rfl) ((charges ok rfl).2 (by rw [clean]; rfl))⟩

variable {b : Bool} {tail : List Late.Event} {prior last : Option Nat} {m : Mode}

theorem effect {session : Bool} {n : Nat}
    (ok : schedule q (initial .effect n) ps = some (t, es))
    (clean : t.stage = .cleanup b)
    (later : Late.execute session (.cleanup b) prior tail = some (m, last)) :
    replies es + (Late.replies tail).length + rank session m ≤
      n + (if session then 5 else 4) + (if t.disk then 2 else 0) +
        bonus q (initial .effect n) := by
  have le := (charges ok rfl).1
  have left := bound (projection ok).1
  have right := Late.bound_with_stops later
  rw [no_more_retries (Late.erase later) (by simp [Mode.ordinal])] at right
  have start : credit (initial .effect n) = n+2 := by cases n <;> rfl
  rw [start, credit, clean] at left
  cases h : t.disk <;> cases session <;> cases b <;>
    simp [h, Stage.rank, rank] at le left right ⊢ <;> omega

theorem delivery {session : Bool} {n : Nat}
    (ok : schedule q (initial .delivery n) ps = some (t, es))
    (clean : t.stage = .cleanup b)
    (later : Late.execute session (.cleanup b) prior tail = some (m, last)) :
    b = true ∧ replies es + (Late.replies tail).length + rank session m ≤
      3 + (if t.disk then 2 else 0) + bonus q (initial .delivery n) := by
  have ran := (projection ok).1
  have broken := (accounting ran).2 rfl
  rw [clean] at broken
  change b = true at broken
  subst b
  refine ⟨rfl, ?_⟩
  have le := (charges ok rfl).1
  have left := bound ran
  have right := Late.bound_with_stops later
  rw [no_more_retries (Late.erase later) (by simp [Mode.ordinal])] at right
  cases h : t.disk <;> simp [h, initial, clean, credit, Stage.rank, rank] at le left right ⊢ <;> omega

-- The spare reply at an empty drain fits under the plan-wide bound:
-- a nonempty plan can have two candidate outputs per occupied slot.
theorem stream_bound {p : Stream.Plan} {a : Stream.State}
    (jobs : 0 < p.jobs) (total : 0 < p.total)
    (path : Stream.Reached p a) (active : a.team.mode = .active)
    (ok : schedule q (initial .effect (pending p.session a)) ps = some (t, es))
    (clean : t.stage = .cleanup b)
    (later : Late.execute p.session (.cleanup b) prior tail = some (m, last)) :
    replies es + (Late.replies tail).length + rank p.session m ≤
      limit p + (if t.disk then 2 else 0) := by
  have capacity := Stream.failure_limit path active
  have size : pending p.session a ≤ 2 * min p.jobs p.total := by
    simp only [Failure.cost, Team.finalCost, ite_true] at capacity
    unfold pending
    omega
  have le := effect ok clean later
  have fit : pending p.session a + bonus q (initial .effect (pending p.session a)) ≤
      2 * min p.jobs p.total := by
    cases h : pending p.session a <;> rcases q with _ | (_ | _ | _) <;>
      simp [bonus, initial, outputs, extra] <;> omega
  unfold limit
  omega

-- One queued cancellation and a later disk stop allow two distinct
-- failed verifications. Delivery is still suppressed throughout.
def longest : List Poll :=
  [{}, { failed := true }, { monitor := true }, {}, { failed := true }, {}]

theorem delivery_peak (session : Bool) :
    let s := initial .delivery 0
    ∃ t es, schedule (some .cancel) s longest = some (t, es) ∧
      t.stage = .cleanup true ∧ t.exitCode = 130 ∧
      Late.execute session (.cleanup true) (some 0) Policy.deliveryTail = some (.done, some 0) ∧
      replies es + (Late.replies Policy.deliveryTail).length = 6 :=
  ⟨_, _, rfl, rfl, rfl, rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler
