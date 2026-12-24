import HoiminOracle.ManagedEnvironmentPool
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.Pool.ITF

open Lean (Json toJson)
open TransitionTrace

-- The shared gate abstracts over the baseline and ordinary test phases.
-- Keep the additional Quint observations here, outside the safety proof.
private structure Snapshot where
  pool : State := {}
  baseline : Bool := true
  seeded : Nat → Bool := fun _ => false
  expired : Nat → Bool := fun _ => false
  errors : Nat := 0
  kills : Nat := 0

private def commands : List Command :=
  [.stop, .drain true true] ++ [0, 1].flatMap fun i =>
    [.create, .reset, .seeded, .failed, .launch, .pass, .kill, .timeout,
      .reaped, .destroy, .removed, .leak].map (Command.worker i)

private def advance (s : Snapshot) (c : Command) : Option Snapshot := do
  let pool ← next 2 s.pool c
  match c with
  | .stop | .drain .. => return { s with pool }
  | .worker w e =>
    -- Restrict the local relation to managed_environment.step. Shutdown
    -- records interrupted work by reap. Only Pass completes its baseline.
    if s.pool.gate == .accepting then
      guard (!s.baseline || (w == 0 && e != .kill && e != .timeout))
    else
      guard (e == .reaped || e == .destroy || e == .removed || e == .leak)
    return {
      pool
      baseline := s.baseline && e != .pass
      seeded := fun i => if i != w then s.seeded i else
        e == .seeded || (s.seeded i && e != .launch)
      expired := fun i => if i == w then e == .timeout else s.expired i
      errors := s.errors + if e == .failed || e == .leak then 1 else 0
      kills := s.kills + if e == .kill then 1 else 0 }

private def phase (s : Snapshot) : String :=
  match s.pool.gate with
  | .accepting => if s.baseline then "Baseline" else "Testing"
  | .closed => "Stopping"
  | .drained => "Drained"

private def slotName (expired : Bool) : Slot → String
  | .unused => "Unused" | .creating => "Creating" | .resetting => "Resetting"
  | .ready => "Ready" | .running => "Running"
  | .dirty => if expired then "Expired" else "Dirty"
  | .retired => "Quarantined" | .destroying => "Destroying"
  | .done => "Done" | .leaked => "Leaked"

private def pairMap (f : Nat → Json) : Json :=
  Json.mkObj [("#map", toJson ([0, 1].map fun i => [number i, f i]))]

private def row (index : Nat) (s : Snapshot) : Json :=
  let slot := s.pool.slots
  let fields := Json.mkObj [
    ("phase", tag (phase s)), ("slot", pairMap fun i => tag (slotName (s.expired i) (slot i))),
    ("seeded", pairMap fun i => toJson (s.seeded i)),
    ("creates", pairMap fun i => number (allocated (slot i))),
    ("destroys", pairMap fun i => number (destroyed (slot i))),
    ("errors", number s.errors), ("kills", number s.kills),
    ("detections", number s.kills), ("stale", toJson false)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def trace : EnvironmentTrace Snapshot Command :=
  { start := {}, commands, advance, row }

private def peerFailure : List Command :=
  [.worker 0 .create, .worker 0 .seeded, .worker 0 .launch, .worker 0 .pass,
   .worker 1 .create, .worker 1 .seeded, .worker 1 .launch, .worker 0 .reset,
   .worker 0 .failed, .worker 1 .reaped, .drain true true,
   .worker 0 .destroy, .worker 1 .destroy, .worker 1 .leak, .worker 0 .removed]

def sensitivity : Bool :=
  trace.detects peerFailure 3 fun s c t =>
    match c with
    | .worker 1 .reaped => some { s with pool := { s.pool with gate := .drained } }
    | .worker 1 .destroy => some s
    | .worker 1 .leak => some { t with errors := s.errors }
    | _ => none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "managed_environment" [("peerFailureStep_0", peerFailure)]

end HoiminOracle.ManagedEnvironment.Pool.ITF
