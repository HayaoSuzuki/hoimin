import HoiminOracle.ManagedEnvironmentModel
import HoiminOracle.AdmissionReads
import HoiminOracle.DispatchRegistration

namespace HoiminOracle.ManagedEnvironment.Admission

open AdmissionReads (Point Requests Clock last monotone published stopped)
open DispatchRegistration (Ticket)

-- Two independent calls to run_owned share the absolute run deadline.
-- Each samples the token and the external gate under its own locks.
structure Sample where
  requests : Requests
  clock : Clock

def Live (s : Sample) (deadline : Nat) : Prop :=
  published s.requests .spawn = false ∧ stopped s.requests .spawn = false ∧
    s.clock .finalClock < deadline

-- The registry lock linearizes reserve against seal. Closing the registry
-- after this point cannot revoke a reservation. The process gates can
-- still deny either attempt.
def reserve (prior : Slot) (sealed : Bool) : Option Slot :=
  step (if sealed then .closed else .accepting) prior
    (if prior == .unused then .create else .reset)

inductive Outcome where
  | discarded | unavailable | deniedHook (atPoint : Point) | failedHook
  | deniedTest (atPoint : Point) | attempted
  deriving DecidableEq, Repr

def decideRun (ticket : Ticket) (prior : Slot) (sealed : Bool) (hook test : Sample)
    (deadline : Nat) (confirmed : Bool) : Outcome :=
  match ticket with
  | .owned _ .queued =>
    if (reserve prior sealed).isNone then .unavailable
    else
      let first := last hook.requests hook.clock deadline
      let second := last test.requests test.clock deadline
      if first ≠ .spawn then .deniedHook first
      else if !confirmed then .failedHook
      else if second ≠ .spawn then .deniedTest second
      else .attempted
  | _ => .discarded

-- An attempted test still needs a supervised, complete, non-cancelled
-- result to make the lease reusable. A denied hook still owns its lease.
def after (prior : Slot) (completed : Bool) : Outcome → Slot
  | .discarded | .unavailable => prior
  | .attempted => if completed then .dirty else .retired
  | _ => .retired

variable {prior : Slot} {sealed waiting confirmed : Bool} {hook test : Sample}
  {deadline : Nat}

theorem reservation_iff :
    (reserve prior sealed).isSome ↔ sealed = false ∧ (prior = .unused ∨ prior = .dirty) := by
  cases prior <;> cases sealed <;> decide

theorem attempt_iff (h₁ : monotone hook.clock) (h₂ : monotone test.clock) :
    decideRun (.owned waiting .queued) prior sealed hook test deadline confirmed = .attempted ↔
      sealed = false ∧ (prior = .unused ∨ prior = .dirty) ∧
        Live hook deadline ∧ confirmed ∧ Live test deadline := by
  have r := reservation_iff (prior := prior) (sealed := sealed)
  have h := AdmissionReads.attempt_iff (r := hook.requests) (deadline := deadline) h₁
  have t := AdmissionReads.attempt_iff (r := test.requests) (deadline := deadline) h₂
  cases a : reserve prior sealed <;> simp [decideRun, Live, a] at r ⊢ <;> grind

theorem drop_before_poll (h : DispatchRegistration.next .submitted .drop = some ticket) :
    decideRun ticket prior sealed hook test deadline confirmed = .discarded := by
  simp [DispatchRegistration.next] at h
  subst ticket
  rfl

theorem drop_after_poll
    (h : DispatchRegistration.next (.owned true .queued) .drop = some ticket) :
    decideRun ticket prior sealed hook test deadline confirmed =
      decideRun (.owned true .queued) prior sealed hook test deadline confirmed := by
  simp [DispatchRegistration.next] at h
  subst ticket
  rfl

theorem reusable_iff (claimed : (reserve prior sealed).isSome) (complete : Bool) :
    let outcome := decideRun (.owned waiting .queued) prior sealed hook test deadline confirmed
    after prior complete outcome = .dirty ↔ outcome = .attempted ∧ complete := by
  cases complete <;> simp [decideRun, Option.isNone_iff_eq_none, Option.isSome_iff_ne_none] at claimed ⊢ <;>
    grind [after]

end HoiminOracle.ManagedEnvironment.Admission
