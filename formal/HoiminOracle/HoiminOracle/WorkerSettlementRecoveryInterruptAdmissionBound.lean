import HoiminOracle.WorkerSettlementRecoveryInterruptAdmission

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission

open Scheduler (Queue Poll bonus)

-- The selector needs the monitor's delivery bit. In particular the
-- admission failure has already set s.disk before any monitor poll.
def choose (q : Queue) (sent : Bool) (s : State) (p : Poll) :=
  Scheduler.select q { s with disk := sent } p

def delivered (sent : Bool) (event : Event) : Bool :=
  sent || event == .stop .disk

def dispatch : Queue → Bool → State → List Poll → Option (State × List Event)
  | _, _, s, [] => some (s, [])
  | q, sent, s, p :: ps => do
    let event := choose q sent s p
    let u ← step s event
    let (t, es) ← dispatch none (delivered sent event) u ps
    return (t, event :: es)

theorem refusal_does_not_mask_monitor (n : Nat) :
    let s := start (n+1)
    let p : Poll := { monitor := true }
    choose none false s p = .stop .disk ∧ Scheduler.select none s p = .reply .ack ∧
      dispatch none false s [p] = some (s, [.stop .disk]) ∧
      retains s (.stop .disk) = false := ⟨rfl, rfl, rfl, rfl⟩

variable {q : Queue} {sent : Bool} {s t : State} {ps : List Poll} {es : List Event}

private theorem charge (q : Queue) (sent : Bool) (s : State) (p : Poll)
    (unique : q = none ∨ sent = false) :
    let e := choose q sent s p
    extra s e + (if delivered sent e then 0 else 1) ≤ (if sent then 0 else 1) + bonus q s := by
  cases q with
  | some c =>
    simp at unique
    subst sent
    rcases s with ⟨stage, _, _⟩
    cases c <;> cases stage <;> first | exact Nat.le_refl _ | exact Nat.zero_le _
  | none =>
    rcases s with ⟨stage, _, _⟩
    rcases p with ⟨monitor, _, _, failed⟩
    cases sent <;> cases monitor <;> cases failed <;> cases stage <;> first | exact Nat.le_refl _ | exact Nat.zero_le _

theorem charges (ok : dispatch q sent s ps = some (t, es))
    (unique : q = none ∨ sent = false) :
    run s es = some t ∧ tally extra s es ≤ (if sent then 0 else 1) + bonus q s := by
  induction ps generalizing s es sent q with
  | nil => cases ok; exact ⟨rfl, Nat.zero_le _⟩
  | cons p ps ih =>
    simp only [dispatch, bind, Option.bind_eq_some_iff, pure, Option.some.injEq] at ok
    obtain ⟨u, first, ⟨_, rest⟩, tail, eq⟩ := ok
    cases eq
    obtain ⟨ran, le⟩ := ih tail (.inl rfl)
    have one := charge q sent s p unique
    simp only [bonus, Nat.add_zero] at le
    refine ⟨?_, ?_⟩
    · rw [run, first]; exact ran
    · simp only [tally, first, Option.elim_some]
      exact Nat.le_trans (Nat.add_le_add_left le _) one

variable {session b : Bool} {n key : Nat} {tail : List Late.Event} {last : Option Nat} {m : Mode}

-- The existing primary occupies the late evidence slot even though it
-- contains no byte measurement. Further stops cannot supply one.
theorem estimate (ok : run (start n) es = some t) (clean : t.stage = .cleanup b)
    (later : Late.execute session (.cleanup b) (some key) tail = some (m, last)) :
    last = some key ∧ replies es + (Late.replies tail).length + rank session m ≤
      n + (if session then 5 else 4) + tally extra (start n) es := by
  have same := Late.first_observation session b (some key) tail (Late.erase later)
  rw [later] at same
  have left := bound ok
  have right := Late.bound_with_stops later
  rw [no_more_retries (Late.erase later) (by simp [Mode.ordinal])] at right
  have base : credit (start n) = n+1 := by cases n <;> rfl
  rw [base, credit, clean] at left
  refine ⟨(Prod.mk.inj (Option.some.inj same)).2, ?_⟩
  cases session <;> cases b <;> simp [rank, Stage.rank] at left right ⊢ <;> omega

theorem stream_bound {p : Stream.Plan} {a : Stream.State}
    (jobs : 0 < p.jobs) (total : 0 < p.total)
    (path : Stream.Reached p a) (active : a.team.mode = .active)
    (ok : dispatch q false (start (pending p.session a)) ps = some (t, es))
    (clean : t.stage = .cleanup b)
    (later : Late.execute p.session (.cleanup b) (some key) tail = some (m, last)) :
    replies es + (Late.replies tail).length + rank p.session m ≤ limit p + 1 := by
  obtain ⟨ran, cost⟩ := charges ok (.inr rfl)
  have le := (estimate ran clean later).2
  have capacity := Stream.failure_limit path active
  have size : pending p.session a ≤ 2 * min p.jobs p.total := by
    simp only [Failure.cost, Team.finalCost, ite_true] at capacity
    unfold pending
    omega
  have fit : pending p.session a + bonus q (start (pending p.session a)) ≤
      2 * min p.jobs p.total := by
    cases h : pending p.session a <;> rcases q with _ | (_ | _ | _) <;>
      simp [bonus, start, initial, outputs, extra] <;> omega
  unfold limit
  simp only [Bool.false_eq_true, ite_false] at cost
  omega

def polls (n : Nat) : List Poll :=
  List.replicate n ({} : Poll) ++ [{ monitor := true }, { failed := true }, { failed := false }]

def worst (n : Nat) : List Event :=
  List.replicate n (.reply .ack) ++ [.stop .disk, .reply .fail, .reply .ack]

theorem witness (n : Nat) :
    dispatch none false (start n) (polls n) =
      some ({ stage := .cleanup false, disk := true }, worst n) ∧
    replies (worst n) = n+2 := by
  induction n with
  | zero => exact ⟨rfl, rfl⟩
  | succ n ih =>
    simp only [polls, worst, List.replicate_succ, List.cons_append]
    constructor
    · rw [dispatch]
      change (do
        let (t, es) ← dispatch none false (start n) (polls n)
        return (t, Event.reply .ack :: es)) = _
      rw [ih.1]
      rfl
    · exact (congrArg (1 + ·) ih.2).trans (by omega)

-- Tight at the stream bound in the abstract machine, with the monitor
-- interrupting the last notice after all candidate outputs succeeded.
theorem attainable (p : Stream.Plan) (jobs : 0 < p.jobs) (total : 0 < p.total) :
    ∃ a : Stream.State, Stream.Reached p a ∧ Failure.enabled a 0 .effect = true ∧
      let n := pending p.session a
      let tail := Policy.suffixEvents p.session
      dispatch none false (start n) (polls n) =
        some ({ stage := .cleanup false, disk := true }, worst n) ∧
      Late.execute p.session (.cleanup false) (some 0) tail = some (.done, some 0) ∧
      replies (worst n) + (Late.replies tail).length = limit p + 1 := by
  obtain ⟨a, path, enabled, peak⟩ := Stream.peak_failure p jobs total
  obtain ⟨ran, cost⟩ := witness (pending p.session a)
  refine ⟨a, path, enabled, ran, ?_, ?_⟩
  · cases p.session <;> rfl
  · rw [cost]
    simp only [Failure.cost, Team.finalCost, ite_true] at peak
    cases h : p.session <;> simp [h, limit, pending, Policy.suffixEvents, Late.replies] at * <;> omega

-- The queue can still add another reply at an empty drain. The plan
-- bound has room for this because a nonempty plan has at least one slot.
theorem empty_drain :
    let ps : List Poll := [{}, { failed := true }, { monitor := true }, { failed := true }, { failed := false }]
    ∃ es, dispatch (some .cancel) false (start 0) ps =
      some ({ stage := .cleanup false, disk := true, cancelled := true }, es) ∧ replies es = 3 :=
  ⟨_, rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission
