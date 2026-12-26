import HoiminOracle.ManagedEnvironmentSession
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.Pool.ITF

open Lean (Json toJson)
open TransitionTrace

private structure Snapshot extends Session.Model where
  seeded : Nat → Bool := fun _ => false
  previous : Nat → Option Event := fun _ => none
  errors : Nat := 0
  nonzero : Nat := 0
  late : Nat := 0

private def commands : List Command :=
  [.stop, .drain true true] ++ [0, 1].flatMap fun i =>
    [.create, .reset, .seeded, .failed, .launch, .pass, .kill, .timeout,
      .outOfMemory, .processLimit, .reaped, .destroy, .removed, .leak].map (Command.worker i)

private def advance (s : Snapshot) (c : Command) : Option Snapshot := do
  let session ← Session.next 2 s.toModel c
  match c with
  | .stop | .drain .. => return { s with toModel := session }
  | .worker w e =>
    return {
      toModel := session
      seeded := fun i => if i != w then s.seeded i else
        e == .seeded || (s.seeded i && e != .launch)
      previous := fun i => if i == w then some e else s.previous i
      nonzero := s.nonzero + if e == .kill then 1 else 0
      late := s.late + if s.pool.gate == .closed && e.returned then 1 else 0
      errors := s.errors + if e == .failed || e == .leak then 1 else 0 }

private def phase (s : Snapshot) : String :=
  match s.pool.gate with
  | .accepting => if s.passed then "Testing" else "Baseline"
  | .closed => "Stopping"
  | .drained => "Drained"

private def slotName (previous : Option Event) : Slot → String
  | .unused => "Unused" | .creating => "Creating" | .resetting => "Resetting"
  | .ready => "Ready" | .running => "Running"
  | .dirty => match previous with
    | some .timeout => "Expired"
    | some .outOfMemory => "MemoryLimited"
    | some .processLimit => "ProcessLimited"
    | _ => "Dirty"
  | .retired => "Quarantined" | .destroying => "Destroying"
  | .done => "Done" | .leaked => "Leaked"

private def pairMap (f : Nat → Json) : Json :=
  Json.mkObj [("#map", toJson ([0, 1].map fun i => [number i, f i]))]

private def row (index : Nat) (s : Snapshot) : Json :=
  let slot := s.pool.slots
  let fields := Json.mkObj [
    ("phase", tag (phase s)), ("passed", toJson s.passed),
    ("slot", pairMap fun i => tag (slotName (s.previous i) (slot i))),
    ("seeded", pairMap fun i => toJson (s.seeded i)),
    ("creates", pairMap fun i => number (allocated (slot i))),
    ("destroys", pairMap fun i => number (destroyed (slot i))),
    ("errors", number s.errors), ("kills", number s.kills),
    ("nonzero", number s.nonzero), ("unscored", number (s.nonzero - s.kills)),
    ("late", number s.late), ("stale", toJson false)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def trace : EnvironmentTrace Snapshot Command :=
  { start := {}, commands, advance, row }

private def peers : List Command :=
  [.worker 0 .create, .worker 0 .seeded, .worker 0 .launch, .worker 0 .pass,
   .worker 1 .create, .worker 1 .seeded, .worker 1 .launch]

private def resetFailure : List Command := [.worker 0 .reset, .worker 0 .failed]

private def peerCleanup : List Command :=
  [.drain true true,
   .worker 0 .destroy, .worker 1 .destroy, .worker 1 .leak, .worker 0 .removed]

private def peerFailure := peers ++ resetFailure ++ [.worker 1 .reaped] ++ peerCleanup

private def peerReset := peers ++ [.worker 1 .pass, .worker 1 .reset] ++
  resetFailure ++ [.worker 1 .failed] ++ peerCleanup

private def lateExit := peers ++ resetFailure ++ [.worker 1 .kill, .drain true true,
  .worker 1 .destroy, .worker 0 .destroy, .worker 1 .leak, .worker 0 .removed]

private def stoppedBaseline (exit : Event) : List Command :=
  [.worker 0 .create, .worker 0 .seeded, .worker 0 .launch, .worker 0 exit,
   .drain true true, .worker 0 .destroy, .worker 0 .removed]

def sensitivity : Bool :=
  (trace.detects lateExit 2 fun _ c t =>
    if c == .worker 1 .kill then some { t with kills := 1 }
    else if c == .drain true true then some { t with late := 0 }
    else none) &&
  (trace.detects peerReset 2 fun _ c t =>
    if c == .worker 1 .failed then some { t with errors := 0 }
    else if c == .drain true true then some { t with errors := 1 }
    else none) &&
  ([Event.kill, .timeout, .outOfMemory, .processLimit].all fun exit =>
    trace.detects (stoppedBaseline exit) 2 fun _ c t =>
      if c == .worker 0 exit then some { t with kills := 1 }
      else if c == .drain true true then some { t with passed := true }
      else none) &&
  trace.detects peerFailure 3 fun s c t =>
    match c with
    | .worker 1 .reaped => some { s with pool := { s.pool with gate := .drained } }
    | .worker 1 .destroy => some s
    | .worker 1 .leak => some { t with errors := s.errors }
    | _ => none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "managed_environment" [("peerFailureStep_0", peerFailure),
    ("peerResetStep_0", peerReset), ("lateExitStep_0", lateExit),
    ("baselineFailureStep_0", stoppedBaseline .kill), ("baselineTimeoutStep_0", stoppedBaseline .timeout),
    ("baselineMemoryStep_0", stoppedBaseline .outOfMemory),
    ("baselineProcessStep_0", stoppedBaseline .processLimit)]

end HoiminOracle.ManagedEnvironment.Pool.ITF
