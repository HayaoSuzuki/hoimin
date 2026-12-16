import HoiminOracle.DiskGuardModel
import HoiminOracle.DispatchRegistrationProofs

namespace HoiminOracle.ShellDrain

open CancellationPool (Action)

-- Only the scheduler owns the effect queue. While it awaits the inner
-- drain, independent workers and cancellation callers may still run.
inductive Position where
  | scheduling | granted (id : Nat) | draining | outer
  deriving DecidableEq, Repr

def Position.owner : Position → Option Nat
  | .granted id => some id
  | _ => none

structure State where
  pc : Position := .scheduling
  disk : DiskGuard.State := DiskGuard.State.initial
    [DiskGuard.executionRoot, DiskGuard.deliveryRoot] [DiskGuard.deliveryRoot]
  gate : CancellationPool.State := {}

def State.aligned (s : State) : Prop := s.gate.owner = s.pc.owner

-- Resuming the loop after an inner drain keeps the dispatch check in
-- place. Other effects (including report delivery) may still be pending.
def State.closed (s : State) : Prop :=
  match s.pc with
  | .scheduling => s.disk.processDrain ≠ .pending
  | .granted _ => False
  | .draining | .outer => True

def result (reaped : Bool) : DiskGuard.Event :=
  if reaped then .processDrainSucceeded else .processDrainFailed

def independent : Action → Bool
  | .record .. | .publish _ | .spawn _ => true
  | .dispatch _ | .insert _ => false

-- Use the raw disk transition so safety does not depend on the
-- model's postcondition filter. The replay also checks the filter.
-- Record exactly the actions that reach the shared dispatch gate.
-- A refused disk admission returns from the loop before taking the lock.
inductive Step (s : State) : List Action → State → Prop where
  | worker {a g} (external : independent a = true)
      (ok : CancellationPool.step s.gate a = some g) :
      Step s [a] { s with gate := g }
  | process {i d g} (pc : s.pc = .scheduling)
      (admit : DiskGuard.transition s.disk .dispatch = some d)
      (grant : CancellationPool.step s.gate (.dispatch i) = some g) :
      Step s [.dispatch i] ⟨if s.gate.published then .scheduling else .granted i, d, g⟩
  -- Analysis and failed worker preparation charge the disk without
  -- reaching the process dispatch lock.
  | charge {d} (pc : s.pc = .scheduling)
      (admit : DiskGuard.transition s.disk .dispatch = some d) :
      Step s [] { s with disk := d }
  | refused (pc : s.pc = .scheduling)
      (reject : DiskGuard.transition s.disk .dispatch = none) :
      Step s [] { s with pc := .outer }
  | insert {i g} (pc : s.pc = .granted i)
      (submit : CancellationPool.step s.gate (.insert i) = some g) :
      Step s [.insert i] { s with pc := .scheduling, gate := g }
  | beginInner (pc : s.pc = .scheduling) :
      Step s [] { s with pc := .draining }
  | resume {r d} (pc : s.pc = .draining)
      (observed : DiskGuard.transition s.disk (result r) = some d) :
      Step s [] { s with pc := .scheduling, disk := d }
  | disk {event d} (other : event ≠ .dispatch)
      (accepted : DiskGuard.transition s.disk event = some d) :
      Step s [] { s with disk := d }
  | leave (pc : s.pc = .scheduling ∨ s.pc = .draining) :
      Step s [] { s with pc := .outer }

inductive Path : State → List Action → State → Prop where
  | nil (s) : Path s [] s
  | cons {s t u gs tail} (head : Step s gs t) (rest : Path t tail u) :
      Path s (gs ++ tail) u

variable {s t : State} {gs : List Action}

theorem Step.aligned (step : Step s gs t) (start : s.aligned) : t.aligned := by
  unfold State.aligned at *
  cases step with
  | worker kind ok =>
    rename_i a g
    cases a <;> simp [independent] at kind
    all_goals simp [CancellationPool.step] at ok
    all_goals obtain ⟨_, rfl⟩ := ok; exact start
  | process pc _ grant =>
    simp only [CancellationPool.step] at grant
    split at grant
    · split at grant
      · rename_i pub
        obtain rfl := Option.some.inj grant
        simpa [pub, pc, Position.owner] using start
      · rename_i pub
        obtain rfl := Option.some.inj grant
        simp [pub, Position.owner]
    · contradiction
  | insert _ submit =>
    simp [CancellationPool.step] at submit
    obtain ⟨_, rfl⟩ := submit
    rfl
  | charge | disk => exact start
  | refused pc _ | beginInner pc | resume pc _ =>
    simpa [pc, Position.owner] using start
  | leave pc => rcases pc with h | h <;> simpa [h, Position.owner] using start

theorem Path.aligned (path : Path s gs t) (start : s.aligned) : t.aligned := by
  induction path with
  | nil => exact start
  | cons head _ ih => exact ih (head.aligned start)

theorem Path.gate (path : Path s gs t) :
    CancellationPool.run s.gate gs = some t.gate := by
  induction path with
  | nil => rfl
  | cons head _ ih =>
    cases head with
    | worker _ ok | process _ _ ok | insert _ ok =>
      simpa [CancellationPool.run, ok] using ih
    | _ => exact ih

end HoiminOracle.ShellDrain
