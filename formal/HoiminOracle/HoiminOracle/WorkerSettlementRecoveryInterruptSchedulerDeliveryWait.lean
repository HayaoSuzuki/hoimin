import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerFinalWrite
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerGrace

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWait

open HoiminOracle.DiskGuard
open FinalWrite (Action Frame Record attempts frame)

-- The final summary has already been computed. Time is sampled at
-- selection points, with the expiry branch polled before delivery.
structure Clock where
  deadline : Nat
  grace : Nat
  cancel : Option Nat
  deriving Repr

def Clock.limit (c : Clock) : Grace.Window :=
  match c.cancel with
  | none => Grace.window .deadline c.deadline c.deadline c.grace
  | some atTick => Grace.window .cancel c.deadline atTick c.grace

def expired (c : Clock) (poll : Nat) := decide (c.limit.due ≤ poll)

theorem never_extends (c : Clock) : c.limit.due ≤ c.deadline + c.grace := by
  unfold Clock.limit
  split
  · exact Nat.le_refl _
  · rw [Grace.cancel_limit]
    omega

theorem cutoff (c : Clock) (poll : Nat) :
    expired c poll = false ↔ poll < c.limit.due := by simp [expired]

-- One blocking task handles the JSONL record. A second task performs
-- both explicit flushes. Only the running task can outlive the driver.
def inRecord : Action → Bool
  | .body | .newline | .recordFlush => true
  | .stdout | .stderr => false

def paused : Action → Frame
  | .body => .fragment
  | .newline => .document
  | _ => .line

def entered : Action → List Action
  | .body => [.body]
  | .newline => [.body, .newline]
  | .recordFlush => [.body, .newline, .recordFlush]
  | .stdout => [.body, .newline, .recordFlush, .stdout]
  | .stderr => [.body, .newline, .recordFlush, .stdout, .stderr]

def record (a : Action) (fail : Bool) : Record :=
  if fail then match a with
    | .body => .body
    | .newline => .newline
    | .recordFlush => .flush
    | _ => .ok
  else .ok

def settled (a : Action) (fail timeout : Bool) : List Action :=
  let calls := attempts (record a fail)
  if timeout && inRecord a then calls.takeWhile inRecord else calls

def observed (a : Action) (fail timeout : Bool) :=
  if timeout then paused a else frame (record a fail)

theorem prefixes (a : Action) (fail : Bool) :
    entered a <+: settled a fail true ∧ settled a fail true <+: settled a fail false := by
  cases a <;> cases fail <;> decide

theorem no_second_task (a : Action) (fail : Bool) (active : inRecord a = true) :
    Action.stdout ∉ settled a fail true ∧ Action.stderr ∉ settled a fail true := by
  cases a <;> cases fail <;> first | contradiction | decide

theorem finish_second_task (fail : Bool) :
    settled .stdout fail true = entered .stdout ++ [.stderr] := by cases fail <;> rfl

theorem late_line (a : Action) (early : paused a ≠ .line) :
    observed a false true ≠ .line ∧ frame (record a false) = .line := by
  exact ⟨early, rfl⟩

-- The task started before the stop and the driver leaves it running
-- at expiry. Its ownership ends at return. A fresh operation is refused.
def abandon (c : Clock) (poll : Nat) (s : ReportAdmissionState) :=
  reportAdmissionStep (reportAdmissionStep { s with now := poll } (.restrict c.limit.due)) .abandon

theorem admission (c : Clock) (poll : Nat) (s : ReportAdmissionState)
    (live : s.driverAlive = true) (prior : s.deadline = some (c.deadline + c.grace)) :
    let restricted := reportAdmissionStep { s with now := poll } (.restrict c.limit.due)
    reportMayStart restricted = !expired c poll := by
  simp [reportAdmissionStep, prior, reportMayStart, live, expired, Nat.min_eq_left (never_extends c)]
  by_cases h : poll < c.limit.due <;> simp [h, Nat.le_of_not_lt, Nat.not_le]

theorem retained (c : Clock) (poll : Nat) (s : ReportAdmissionState) (active : s.task = .active) :
    let detached := abandon c poll s
    reportOwnerHeld detached = true ∧ reportOwnerHeld (reportAdmissionStep detached .finish) = false ∧
    (reportAdmissionStep { detached with task := .queued } .start).task = .refused := by
  simp [abandon, reportOwnerHeld, reportAdmissionStep, reportMayStart, active] <;> decide

-- The CLI relinquishes its own handle at return. Before expiry both
-- tasks have joined. At expiry the task held at the barrier remains active.
def ownership (c : Clock) (poll : Nat) (s : ReportAdmissionState) : Bool × Bool :=
  let current := if expired c poll then s else reportAdmissionStep s .finish
  let detached := abandon c poll current
  (reportOwnerHeld detached, reportOwnerHeld (reportAdmissionStep detached .finish))

theorem lifetime (c : Clock) (poll : Nat) (s : ReportAdmissionState) (active : s.task = .active) :
    ownership c poll s = (expired c poll, false) := by
  unfold ownership
  cases expiry : expired c poll
  · simp [abandon, reportAdmissionStep, reportOwnerHeld, active] <;> decide
  · have h := retained c poll s active
    exact Prod.ext h.1 h.2.1

-- Additional clock changes, abandonments or start attempts cannot
-- reclaim an active task or resurrect one that has already returned.
theorem returned_stable (es : List ReportAdmissionEvent) (s : ReportAdmissionState)
    (gone : s.driverAlive = false) (done : s.task = .returned) :
    let last := es.foldl reportAdmissionStep s
    last.driverAlive = false ∧ last.task = .returned := by
  induction es generalizing s with
  | nil => exact ⟨gone, done⟩
  | cons e es ih =>
    apply ih
    · cases e <;> simp [reportAdmissionStep, gone, done]
    · cases e <;> simp [reportAdmissionStep, done]

theorem release_iff (es : List ReportAdmissionEvent) (s : ReportAdmissionState)
    (gone : s.driverAlive = false) (active : s.task = .active) :
    reportOwnerHeld (es.foldl reportAdmissionStep s) = false ↔ ReportAdmissionEvent.finish ∈ es := by
  induction es generalizing s with
  | nil => simp [reportOwnerHeld, gone, active] <;> decide
  | cons e es ih =>
    rw [List.foldl_cons, List.mem_cons]
    cases e with
    | finish =>
      have stable := returned_stable es (reportAdmissionStep s .finish)
        (by simp [reportAdmissionStep, gone, active]) (by simp [reportAdmissionStep, active])
      simp [reportOwnerHeld, stable.1, stable.2] <;> decide
    | _ =>
      simp only [reduceCtorEq, false_or]
      apply ih <;> simp [reportAdmissionStep, gone, active]

-- A fresh session with all executed outcomes durable, successful capacity
-- and execution cleanup, and no other errors or timeouts during close.
def session (a : Action) (fail timeout complete : Bool) : SessionDelivery :=
  let evidence : DeliveryEvidence :=
    ⟨true, record a fail == .ok, !(fail && !inRecord a), !timeout⟩
  { deliverSession evidence complete true with
    reportComplete := if observed a fail timeout == .line then some complete else none }

theorem finish_gate (a : Action) (fail timeout complete : Bool) :
    let s := session a fail timeout complete
    s.finishRequested = (!fail && !timeout) ∧ s.finished = s.finishRequested ∧
    s.complete = (s.finished && complete) := by
  cases a <;> cases fail <;> cases timeout <;> exact ⟨rfl, rfl, rfl⟩

theorem resume (a : Action) (fail timeout complete : Bool) :
    let next := resumeAfterDelivery (session a fail timeout complete) complete
    next.resumesPrior = (fail || timeout || !complete) ∧
    next.executesMore = (!complete || (!fail && !timeout)) := by
  have gate := finish_gate a fail timeout complete
  simp only [resumeAfterDelivery, gate.2.2, gate.2.1, gate.1]
  cases fail <;> cases timeout <;> cases complete <;> decide

-- After the driver has returned, success and failure at the held
-- operation are indistinguishable to the session and the next resume.
theorem late_result (a : Action) (complete : Bool) :
    session a true true complete = session a false true complete := by
  cases a <;> rfl

theorem frame_change (a : Action) (fail timeout : Bool) :
    observed a fail timeout ≠ frame (record a fail) ↔
      timeout = true ∧ fail = false ∧ (a = .body ∨ a = .newline) := by
  cases a <;> cases fail <;> cases timeout <;> decide

theorem after_expiry (c : Clock) (poll : Nat) (late : c.limit.due ≤ poll)
    (a : Action) (fail complete : Bool) :
    let s := session a fail (expired c poll) complete
    s.finished = false ∧ s.exitCode = none ∧
    (resumeAfterDelivery s complete).executesMore = !complete := by
  have timeout : expired c poll = true := by simp [expired, late]
  rw [timeout]
  cases a <;> cases fail <;> cases complete <;> exact ⟨rfl, rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWait
