import HoiminOracle.BaselineHandoffCases
import HoiminOracle.MutationScoreExitPolicyModel
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerGrace

namespace HoiminOracle.BaselineOutput.Handoff.Serial

open HoiminOracle.WorkerSettlement HoiminOracle.MutationScoreExitPolicy
open HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler

-- A stop observed while a serial effect is pending allows that same
-- future to finish during grace. The shell samples time again on return.
def accepted (stop : Team.Cause) (deadline observed grace : Nat) (returned : Option Nat) : Bool :=
  match returned with
  | none => false
  | some now => decide (now < (Grace.window stop deadline observed grace).due)

theorem admission_agrees (stop : Team.Cause) (deadline observed grace : Nat)
    (returned : Option Nat) (s : Recovery.Interrupt.State) :
    accepted stop deadline observed grace returned = true ↔
      Grace.admit stop (Grace.window stop deadline observed grace) returned s =
        .ok (s, some stop) := by
  cases returned <;> simp [accepted, Grace.admit]

theorem cancellation_bound (deadline observed grace now : Nat) :
    accepted .cancel deadline observed grace (some now) = true ↔
      now < deadline + grace ∧ now < observed + grace := by
  simp [accepted, Grace.cancel_limit]
  omega

-- In particular a worker can finish just as grace expires. An already
-- complete stdout line is insufficient evidence of an accepted effect.
theorem at_cutoff (stop : Team.Cause) (deadline observed grace : Nat) :
    let due := (Grace.window stop deadline observed grace).due
    (primary .ok).stdout = true ∧ accepted stop deadline observed grace (some due) = false := by
  simp [primary, accepted]

inductive Site where
  | header | body | primary
  deriving DecidableEq

inductive Timing where
  | normal | cancelEarly | cancelLate | deadlineEarly | deadlineLate | diskEarly | diskLate
  deriving DecidableEq, BEq

def Timing.inside : Timing → Bool
  | .normal => true
  | .cancelEarly => accepted .cancel 60 10 5 (some 11)
  | .cancelLate => accepted .cancel 60 10 5 none
  | .deadlineEarly => accepted .deadline 60 60 5 (some 61)
  | .deadlineLate => accepted .deadline 60 60 5 none
  | .diskEarly => accepted .disk 60 10 5 (some 11)
  | .diskLate => accepted .disk 60 10 5 none

structure Scenario where
  site : Site
  flush : Bool
  timing : Timing

def Scenario.trace (c : Scenario) : Trace :=
  let result := if c.timing.inside then Attempt.ok else
    if c.flush then .dropFlush else .dropWrite
  let ns := diagnostics .exitFailure File.one.source
  match c.site with
  | .header => dispatch .ok (fun i => if i = 0 then result else .ok) 0 ns
  | .body => dispatch .ok (fun i => if i = 1 then result else .ok) 0 ns
  | .primary => dispatch result (fun _ => .ok) 0 ns

-- Project only accepted baseline acknowledgements and stop events.
-- Observation in the selector does not yet deliver a stop to the machine.
inductive Step where
  | baseline | cancel | deadline | disk
  deriving DecidableEq, BEq

def Timing.queued : Timing → List Step
  | .normal => []
  | .cancelEarly | .cancelLate => [.cancel]
  | .deadlineEarly | .deadlineLate => [.deadline]
  | .diskEarly | .diskLate => [.disk]

def Scenario.steps (c : Scenario) : List Step :=
  if c.timing.inside && c.trace.reply == .acknowledged then
    .baseline :: c.timing.queued
  else []

def Scenario.diskDiagnostic (c : Scenario) : Bool := c.steps.contains .disk

-- One failed baseline, optional disk stop, no session or archive, and
-- successful finalization if the serial result is accepted.
def Scenario.exit (c : Scenario) : Option Nat :=
  if c.steps.contains .baseline then
    some (exitCode {
      baselineFailed := true
      infrastructureError := c.diskDiagnostic
      interrupted := c.steps.contains .cancel
      incomplete := c.steps.contains .deadline || c.diskDiagnostic })
  else none

def scenarios : List Scenario :=
  [.header, .body, .primary].flatMap fun site =>
    [false, true].flatMap fun flush =>
      [.normal, .cancelEarly, .cancelLate, .deadlineEarly, .deadlineLate, .diskEarly, .diskLate].map
        fun timing => ⟨site, flush, timing⟩

theorem step_order (site : Site) (flush : Bool) (timing : Timing) :
    let c := Scenario.mk site flush timing
    c.steps = (if timing.inside then .baseline :: timing.queued else []) ∧
      (c.steps ≠ [] → c.trace.stdout = true) := by
  cases timing <;> cases site <;> cases flush <;> decide +kernel

theorem failed_baseline (site : Site) (flush : Bool) :
    (Scenario.mk site flush .normal).exit = some 3 ∧
    (Scenario.mk site flush .cancelEarly).exit = some 130 ∧
    (Scenario.mk site flush .deadlineEarly).exit = some 3 ∧
    (Scenario.mk site flush .cancelLate).exit = none ∧
    (Scenario.mk site flush .deadlineLate).exit = none := by
  cases site <;> cases flush <;> decide +kernel

theorem disk_stop (site : Site) (flush : Bool) :
    let early := Scenario.mk site flush .diskEarly
    let late := Scenario.mk site flush .diskLate
    early.trace.stdout = true ∧ early.diskDiagnostic = true ∧ early.exit = some 2 ∧
      late.diskDiagnostic = false ∧ late.exit = none := by
  cases site <;> cases flush <;> decide +kernel

theorem disk_bound (deadline observed grace now : Nat) :
    accepted .disk deadline observed grace (some now) = true ↔ now < observed + grace := by
  simp [accepted, Grace.window]

end HoiminOracle.BaselineOutput.Handoff.Serial
