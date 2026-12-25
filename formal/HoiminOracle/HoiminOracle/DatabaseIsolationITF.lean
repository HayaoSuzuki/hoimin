import HoiminOracle.DatabaseIsolationSession
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.DatabaseIsolation.ITF
open Lean (Json toJson)
open Session TransitionTrace

private structure Snapshot extends State where
  stale : Bool := false

private def advance (s : Snapshot) (c : Command) : Option Snapshot := do
  let t ← step 2 s.toState c
  return ⟨t, s.stale || contaminated s.toState c⟩

private def phase : Stage → String
  | .preparing => "Preparing" | .baseline => "Baseline" | .testing => "Testing"
  | .stopping => "Stopping" | .cleaned => "Cleaned" | .leaked => "Leaked"

private def slot (s : State) (i : Nat) : Json :=
  tag (match (s.cells i).phase with
    | .ready => "Ready" | .reading _ => "Reading" | .retired => "Retired"
    | .dirty => if s.expired i then "TimedOut" else "Dirty")

-- Quint uses -1 for seed and zero-based worker indices for committed rows.
private def value : Nat → Json
  | 0 => Json.mkObj [("#bigint", toJson "-1")]
  | i + 1 => number i

private def pair (f : Nat → Json) : Json :=
  Json.mkObj [("#map", toJson ([0, 1].map fun i => [number i, f i]))]

private def row (index : Nat) (s : Snapshot) : Json :=
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]),
    ("phase", tag (phase s.stage)), ("slots", pair (slot s.toState)),
    ("cells", pair fun i => value (s.cells i).row), ("contaminated", toJson s.stale),
    ("failed", toJson s.failed), ("kills", number s.kills)]

private def commands : List Command :=
  [.provision false, .provision true, .stop, .dispose false, .dispose true] ++
    [0, 1].flatMap fun w =>
      [.start w, .finish w .pass, .finish w .detected, .finish w .expired,
       .restore w true, .restore w false, .drain w]

private def trace : EnvironmentTrace Snapshot Command :=
  { start := {}, commands, advance, row }

private def baseline : List Command := [.provision true, .start 0]
private def ready := baseline ++ [.finish 0 .pass, .restore 0 true]
private def overlap := ready ++ [.start 0, .start 1]
private def reverseReturns := overlap ++
  [.finish 1 .detected, .finish 0 .pass, .stop, .dispose true]
private def resetFailure := overlap ++
  [.finish 0 .pass, .restore 0 false, .drain 1, .dispose false]
private def timeoutRetry := ready ++
  [.start 0, .finish 0 .expired, .start 1, .restore 0 true, .start 0,
   .finish 0 .detected, .stop, .drain 1, .dispose true]
private def failedBaseline (r : Result) := baseline ++ [.finish 0 r, .dispose true]
private def failedSetup : List Command := [.provision false, .dispose true]

def sensitivity : Bool :=
  (trace.detects reverseReturns 3 fun _ c t =>
    match c with
    | .start 1 => some { t with cells := replace t.cells 0 (t.cells 1) }
    | .finish 1 .detected => some { t with kills := 2 }
    | .finish 0 .pass => if t.stage == .testing then some { t with stale := true } else none
    | _ => none) &&
  (trace.detects resetFailure 2 fun _ c t =>
    match c with
    | .restore 0 false => some { t with failed := false }
    | .drain 1 => some { t with stage := .leaked }
    | _ => none) &&
  (trace.detects timeoutRetry 3 fun s c t =>
    match c with
    | .finish 0 .expired => some { t with kills := 1 }
    | .restore 0 true => if s.expired 0 then
        some { t with cells := replace t.cells 0 { initial with row := (s.cells 0).row } } else none
    | .start 0 => if reading (s.cells 1) then some { t with cells := replace t.cells 1 initial } else none
    | _ => none) &&
  (trace.detects failedSetup 1 fun _ c t =>
    if c == .provision false then some { t with failed := false } else none) &&
  [Result.expired, .detected].all fun r =>
    trace.detects (failedBaseline r) 1 fun _ c t =>
      if c == .finish 0 r then some { t with kills := 1 } else none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "database_isolation" [
    ("overlapStep_0", reverseReturns), ("resetFailureStep_0", resetFailure),
    ("timeoutRetryStep_0", timeoutRetry), ("provisioningFailureStep_0", failedSetup),
    ("failedBaselineStep_0", failedBaseline .detected),
    ("baselineTimeoutStep_0", failedBaseline .expired)]
    13 ["phase", "slots", "cells", "contaminated", "failed", "kills"]

end HoiminOracle.DatabaseIsolation.ITF
