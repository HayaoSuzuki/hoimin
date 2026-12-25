import HoiminOracle.ManagedSelection
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.ManagedSelection.ITF

open Lean (Json toJson)
open TransitionTrace

private def phaseName : Phase → String
  | .planning => "Planning" | .planned => "Planned" | .verified => "Verified"
  | .loaded => "Loaded" | .copied => "Copied" | .admitted => "Admitted"
  | .rejected => "Rejected" | .active => "Active" | .closing => "Closing" | .closed => "Closed"

private def nameTag : ManagedSelection.Name → String
  | .plain => "Plain" | .missing => "Missing" | .database => "Database" | .queue => "Queue"

private def changes (v : Changes) : Json := Json.mkObj [
  ("project", toJson v.project), ("hook", toJson v.hook), ("seed", toJson v.seed)]

private def row (i : Nat) (s : State) : Json :=
  let fields := Json.mkObj [
    ("phase", tag (phaseName s.phase)), ("name", tag (nameTag s.name)),
    ("reads", toJson (s.name != .plain)), ("conflict", toJson s.conflict),
    ("changed", changes s.changed), ("verified", changes s.verified),
    ("projectAtReload", toJson s.projectAtReload), ("copied", changes s.copied),
    ("reserved", number s.reserved.toNat), ("reaped", toJson s.reaped),
    ("output", toJson s.output), ("submitted", number s.submitted.toNat)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson i)]), ("s", fields)]

private def trace : EnvironmentTrace State Command := {
  start := {}
  commands := [.plan .plain, .plan .database, .plan .queue, .plan .missing, .conflict,
    .change .project, .change .hook, .change .seed, .verify, .reload, .capture, .preflight,
    .reserve, .close, .reap, .drain, .dispose]
  advance := next
  row }

private def verified : List Command := [.plan .database, .verify]
private def verifyFailure : List Command := [.plan .database, .change .seed, .verify]
private def reloadFailure := verified ++ [.change .project, .reload]
private def staleCopy := verified ++ [.reload, .change .seed, .capture, .change .seed, .preflight]
private def live : List Command := [.plan .queue, .verify, .reload, .capture, .change .hook, .preflight]
private def finish : List Command := [.close, .drain, .reap, .dispose]
private def admitted := verified ++ [.change .hook, .reload, .change .hook, .capture, .preflight]
private def plain : List Command :=
  [.plan .plain, .change .project, .verify, .reload, .capture, .preflight] ++ finish

def sensitivity : Bool :=
  (trace.detects verifyFailure 1 fun _ c t =>
    if c == .verify then some { t with phase := .verified } else none) &&
  (trace.detects reloadFailure 1 fun _ c t =>
    if c == .reload then some { t with phase := .loaded } else none) &&
  ([staleCopy, live].all fun path => trace.detects path 1 fun _ c t =>
    if c == .preflight then some { t with phase := .admitted } else none) &&
  (trace.detects (admitted ++ finish) 2 fun _ c t =>
    if c == .preflight then some { t with reserved := true }
    else if c == .dispose then some { t with submitted := true }
    else none) &&
  (trace.detects (admitted ++ [.reserve] ++ finish) 3 fun _ c t =>
    match c with
    | .reload => some { t with phase := .rejected }
    | .drain => some { t with submitted := true }
    | .dispose => some { t with submitted := false }
    | _ => none) &&
  (trace.detects plain 1 fun _ c t =>
    if c == .close then some { t with phase := .active, reserved := true } else none)

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_selection" [
    ("conflictStep_0", [.conflict]), ("unknownStep_0", [.plan .missing]),
    ("verifyStep_0", verifyFailure), ("projectStep_0", reloadFailure),
    ("staleCopyStep_0", staleCopy), ("liveStep_0", live), ("plainStep_0", plain),
    ("emptyStep_0", admitted ++ finish), ("reservedStep_0", admitted ++ [.reserve] ++ finish)] 12

end HoiminOracle.ManagedEnvironment.ManagedSelection.ITF
