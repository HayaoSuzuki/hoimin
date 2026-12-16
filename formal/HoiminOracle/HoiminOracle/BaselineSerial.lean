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

inductive Step where
  | baseline | cancel | deadline | disk
  deriving DecidableEq, BEq

def stopStep : Team.Cause → Step
  | .cancel => .cancel
  | .deadline => .deadline
  | .disk => .disk

-- A worker reply and its acceptance by the machine are different events.
def deliver (trace : Trace) (stop : Team.Cause) (deadline observed grace : Nat)
    (sample : Option Nat) : List Step :=
  if accepted stop deadline observed grace sample = true ∧ trace.reply = .acknowledged then
    [.baseline, stopStep stop]
  else []

theorem delivered_iff (trace : Trace) (stop : Team.Cause) (deadline observed grace : Nat)
    (sample : Option Nat) :
    deliver trace stop deadline observed grace sample ≠ [] ↔
      trace.reply = .acknowledged ∧
      ∃ now, sample = some now ∧ now < (Grace.window stop deadline observed grace).due := by
  cases sample <;> simp [deliver, accepted, and_comm]

theorem delivered_source (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (ns : List Notice) (stop : Team.Cause) (deadline observed grace : Nat) (sample : Option Nat)
    (delivered : deliver (dispatch output outcome index ns) stop deadline observed grace sample ≠ []) :
    let t := dispatch output outcome index ns
    t.stdout = true ∧ t.quiescent = true ∧
      deliver t stop deadline observed grace sample = [.baseline, stopStep stop] := by
  have reply := ((delivered_iff ..).mp delivered).1
  have source := reply_source output outcome index ns 0 (by simp [Trace.ack, reply])
  refine ⟨source.1, source.2.2, ?_⟩
  unfold deliver at *
  split <;> simp_all

theorem fresh_sample (trace : Trace) (ready : trace.reply = .acknowledged)
    (stop : Team.Cause) (deadline observed grace first delay : Nat)
    (before : first < (Grace.window stop deadline observed grace).due) :
    deliver trace stop deadline observed grace (some first) ≠ [] ∧
    (deliver trace stop deadline observed grace (some (first + delay)) = [] ↔
      (Grace.window stop deadline observed grace).due - first ≤ delay) := by
  constructor
  · exact (delivered_iff ..).mpr ⟨ready, first, rfl, before⟩
  · simp [deliver, accepted, ready]
    omega

inductive Trigger where
  | normal | cancel | deadline | disk | lateCancel
  deriving DecidableEq, BEq

-- lateCancel makes both the deadline and cancellation ready before polling.
def Trigger.stop (t : Trigger) : Queue :=
  priority false none false {
    monitor := t == .disk
    cancel := t == .cancel || t == .lateCancel
    deadline := t == .deadline || t == .lateCancel }

def Trigger.observed : Trigger → Nat
  | .deadline => 60
  | .lateCancel => 61
  | _ => 10

inductive Sample where
  | early | waiting | exact | after
  deriving DecidableEq, BEq

def Sample.time (sample : Sample) (due : Nat) : Option Nat :=
  match sample with
  | .early => some (due - 4)
  | .waiting => none
  | .exact => some due
  | .after => some (due + 1)

structure Scenario where
  site : Site
  flush : Bool
  trigger : Trigger
  sample : Sample

def Scenario.trace (c : Scenario) : Trace :=
  let result := if c.sample != .waiting then Attempt.ok else
    if c.flush then .dropFlush else .dropWrite
  let ns := diagnostics .exitFailure File.one.source
  match c.site with
  | .header => dispatch .ok (fun i => if i = 0 then result else .ok) 0 ns
  | .body => dispatch .ok (fun i => if i = 1 then result else .ok) 0 ns
  | .primary => dispatch result (fun _ => .ok) 0 ns

def Scenario.window (c : Scenario) (stop : Team.Cause) : Grace.Window :=
  Grace.window stop 60 c.trigger.observed 5

def Scenario.steps (c : Scenario) : List Step :=
  match c.trigger.stop with
  | none => if c.trace.reply == .acknowledged then [.baseline] else []
  | some stop => deliver c.trace stop 60 c.trigger.observed 5 (c.sample.time (c.window stop).due)

def Scenario.expiry (c : Scenario) : Option Team.Cause := do
  let stop ← c.trigger.stop
  if c.steps.isEmpty then some (c.window stop).cause else none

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
      { site, flush, trigger := .normal, sample := .early : Scenario } ::
        [.cancel, .deadline, .disk, .lateCancel].flatMap fun trigger =>
          [.early, .waiting, .exact, .after].map fun sample => ⟨site, flush, trigger, sample⟩

theorem step_order (site : Site) (flush : Bool) (trigger : Trigger) (sample : Sample)
    (valid : trigger = .normal → sample = .early) :
    let c := Scenario.mk site flush trigger sample
    c.steps = (if sample = .early then .baseline :: trigger.stop.toList.map stopStep else []) ∧
      (c.steps ≠ [] → c.trace.stdout = true) := by
  cases trigger <;> cases sample <;> try simp at valid
  all_goals cases site <;> cases flush <;> decide +kernel

theorem failed_baseline (site : Site) (flush : Bool) :
    (Scenario.mk site flush .normal .early).exit = some 3 ∧
    (Scenario.mk site flush .cancel .early).exit = some 130 ∧
    (Scenario.mk site flush .deadline .early).exit = some 3 ∧
    (Scenario.mk site flush .lateCancel .early).exit = some 130 ∧
    (Scenario.mk site flush .disk .early).exit = some 2 := by
  cases site <;> cases flush <;> decide +kernel

theorem ready_at_cutoff (site : Site) (flush : Bool) (trigger : Trigger)
    (stopped : trigger ≠ .normal) :
    let c := Scenario.mk site flush trigger .exact
    c.trace.reply = .acknowledged ∧ c.trace.stdout = true ∧ c.steps = [] ∧
      c.exit = none ∧ c.diskDiagnostic = false := by
  cases trigger <;> try contradiction
  all_goals cases site <;> cases flush <;> decide +kernel

theorem late_cancel_expiry (site : Site) (flush : Bool) :
    (Scenario.mk site flush .lateCancel .early).steps = [.baseline, .cancel] ∧
    (Scenario.mk site flush .lateCancel .exact).expiry = some .deadline := by
  cases site <;> cases flush <;> decide +kernel

theorem disk_bound (deadline observed grace now : Nat) :
    accepted .disk deadline observed grace (some now) = true ↔ now < observed + grace := by
  simp [accepted, Grace.window]

end HoiminOracle.BaselineOutput.Handoff.Serial
