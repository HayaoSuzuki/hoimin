import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerGrace

namespace HoiminOracle.ShutdownWindow

open HoiminOracle.WorkerSettlement
open HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler

-- Time is measured from an origin in whole ticks. A checked addition
-- that fails leaves the anchor unchanged, even if some ticks remain.
def checkedDue (limit anchor grace : Nat) : Nat :=
  if anchor + grace ≤ limit then anchor + grace else anchor

theorem due_bounds (limit anchor grace : Nat) (fits : anchor ≤ limit) :
    anchor ≤ checkedDue limit anchor grace ∧
    checkedDue limit anchor grace ≤ min limit (anchor + grace) := by
  unfold checkedDue
  split <;> omega

-- A later anchor can lose the entire grace interval. It is unsound to
-- distribute checked addition across the cancellation/deadline minimum.
theorem nonmonotone :
    checkedDue 10 (min 6 8) 4 = 10 ∧
    min (checkedDue 10 6 4) (checkedDue 10 8 4) = 8 := by
  decide +kernel

inductive Cause where
  | timeout | cancellation | failure
  deriving DecidableEq, BEq

structure Budget where
  cause : Cause
  due : Nat
  deriving DecidableEq, BEq

def cause : Team.Cause → Cause
  | .deadline => .timeout
  | .cancel => .cancellation
  | .disk => .failure

def anchor (stop : Team.Cause) (deadline observed : Nat) : Nat :=
  match stop with
  | .deadline => deadline
  | .cancel => min deadline observed
  | .disk => observed

def budget (limit : Nat) (stop : Team.Cause) (deadline observed grace : Nat) : Budget :=
  ⟨cause (Grace.window stop deadline observed grace).cause,
    checkedDue limit (anchor stop deadline observed) grace⟩

theorem due_eq (stop : Team.Cause) (deadline observed grace : Nat) :
    (Grace.window stop deadline observed grace).due = anchor stop deadline observed + grace := by
  cases stop
  all_goals first | rfl | exact Grace.cancel_limit ..

theorem refines (limit : Nat) (stop : Team.Cause) (deadline observed grace : Nat)
    (fits : (Grace.window stop deadline observed grace).due ≤ limit) :
    (budget limit stop deadline observed grace).due =
      (Grace.window stop deadline observed grace).due := by
  rw [due_eq] at fits ⊢
  simp [budget, checkedDue, fits]

theorem overflow (limit : Nat) (stop : Team.Cause) (deadline observed grace : Nat)
    (over : limit < (Grace.window stop deadline observed grace).due) :
    (budget limit stop deadline observed grace).due = anchor stop deadline observed := by
  rw [due_eq] at over
  simp [budget, checkedDue, Nat.not_le.mpr over]

theorem no_extension (limit : Nat) (stop : Team.Cause) (deadline observed grace now : Nat)
    (h : now < (budget limit stop deadline observed grace).due) :
    now < (Grace.window stop deadline observed grace).due := by
  rw [due_eq]
  simp only [budget, checkedDue] at h
  split at h <;> omega

-- If checked addition fails, no sample taken at or after the
-- selected anchor can pass the strict test. A cancellation recorded
-- before the deadline can have an earlier anchor than the poll.
theorem overflow_rejects (limit : Nat) (stop : Team.Cause) (deadline observed grace now : Nat)
    (over : limit < (Grace.window stop deadline observed grace).due)
    (elapsed : anchor stop deadline observed ≤ now) :
    ¬ now < (budget limit stop deadline observed grace).due := by
  rw [overflow _ _ _ _ _ over]
  exact Nat.not_lt.mpr elapsed

-- During cleanup a failed measurement is bounded by the cleanup
-- deadline. Equal deadlines retain the cleanup cause.
def bounded (failure cleanup : Budget) : Budget :=
  if failure.due < cleanup.due then failure else cleanup

theorem bounded_due (failure cleanup : Budget) :
    (bounded failure cleanup).due = min failure.due cleanup.due := by
  unfold bounded
  split <;> omega

theorem tie (failure cleanup : Budget) (eq : failure.due = cleanup.due) :
    bounded failure cleanup = cleanup := by
  simp [bounded, eq]

inductive Event where
  | deadline | cancel | disk | failure | finish | abort | measurement | other
  deriving DecidableEq, BEq

structure Input where
  event : Event
  deadline : Nat
  observed : Nat
  request : Option Nat
  grace : Nat

-- Outer finalization uses the run deadline on success and a failure
-- window on error. Only cancellation consults the recorded request.
def Input.candidate (i : Input) (limit : Nat) : Option Budget :=
  match i.event with
  | .deadline | .finish => some (budget limit .deadline i.deadline i.observed i.grace)
  | .cancel => some (budget limit .cancel i.deadline (i.request.getD i.observed) i.grace)
  | .disk | .failure | .abort => some (budget limit .disk i.deadline i.observed i.grace)
  | .measurement => some (bounded (budget limit .disk i.deadline i.observed i.grace)
      (budget limit .deadline i.deadline i.observed i.grace))
  | .other => none

-- Clipping happens after each checked addition. Overflow can alter
-- the selected cause, even with the same grace and poll time.
theorem measurement_cause :
    let i : Input := ⟨.measurement, 6, 8, none, 4⟩
    i.candidate 16 = some ⟨.timeout, 10⟩ ∧
      i.candidate 10 = some ⟨.failure, 8⟩ := by
  decide +kernel

-- The event's return value can be absent even with an active budget.
def activate (active candidate : Option Budget) : Option Budget × Option Budget :=
  match candidate with
  | none => (active, none)
  | some b =>
    let retained := active.getD b
    (some retained, some retained)

theorem reuse (active b : Budget) :
    activate (some active) (some b) = (some active, some active) ∧
    activate (some active) none = (some active, none) := by
  exact ⟨rfl, rfl⟩

def run (limit : Nat) (active : Option Budget) (events : List Input) : Option Budget :=
  events.foldl (fun a i => (activate a (i.candidate limit)).1) active

theorem retained (limit : Nat) (active : Budget) (events : List Input) :
    run limit (some active) events = some active := by
  induction events with
  | nil => rfl
  | cons i rest ih =>
    change run limit (activate (some active) (i.candidate limit)).1 rest = _
    cases i.candidate limit <;> exact ih

theorem first (limit : Nat) (events : List Input) :
    run limit none events = events.findSome? (fun i => i.candidate limit) := by
  induction events with
  | nil => rfl
  | cons i rest ih =>
    change run limit (activate none (i.candidate limit)).1 rest = _
    cases h : i.candidate limit with
    | none => simpa [activate, List.findSome?, h] using ih
    | some b => simpa [activate, List.findSome?, h] using retained limit b rest

def inputs : List Input :=
  [0, 2, 4, 5, 6, 7].flatMap fun grace =>
    [4, 6, 8].flatMap fun observed =>
      let events : List Event := [.disk, .failure, .finish, .abort, .measurement, .other] ++
        (if 6 ≤ observed then [.deadline] else [])
      let requests := none :: ([4, 5, 6, 7].filter (· ≤ observed)).map some
      events.map (fun e => ⟨e, 6, observed, none, grace⟩) ++
        requests.map (fun r => ⟨.cancel, 6, observed, r, grace⟩)

end HoiminOracle.ShutdownWindow
