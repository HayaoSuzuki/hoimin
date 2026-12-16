import HoiminOracle.AnalysisDiagnosticProofs
import HoiminOracle.TransitionTrace

namespace HoiminOracle.AnalysisDiagnostics.ITF
open Lean (Json toJson)
open TransitionTrace

def phase : State → String
  | .analyzing => "Analyzing"
  | .warning _ => "Warning"
  | .released .read => "Reading"
  | .released .nextFile => "NextFile"
  | .released .verify => "Verifying"
  | .stopped _ .cancel => "Cancelled"
  | .stopped _ .deadline => "Expired"
  | .stopped _ .failure => "ReportingFailure"

def result : Reply → String
  | .accepted => "Accepted" | .duplicate => "Duplicate" | .late => "Late"
  | .invalid .missingSpool => "MissingSpool"
  | .invalid .missingCandidate => "MissingCandidate"

def spool : Spool → String
  | .absent => "Absent" | .empty => "Empty" | .populated => "Populated"

def stopName : Stop → String
  | .cancel => "Cancel" | .deadline => "Deadline" | .failure => "FailOutput"

private def report (i : Input) : Json :=
  Json.mkObj [("spool", tag (if i.truncated then "Truncated" else spool i.spool)),
    ("diagnostics", toJson (i.diagnostics.map number))]

-- Quint uses one ordinary final target. A truncated reply carries a
-- populated spool. The generated graph also exercises the other shapes.
private def ordinary (sp : Spool) (ds : List Nat) (truncated := false) : Input :=
  ⟨.ordinary, false, sp, truncated, ds⟩

private structure Replay where
  input : Input := ordinary .absent []
  state : State := .analyzing
  sent : List Nat := []
  deriving Repr, DecidableEq

private inductive Command
  | finish (i : Input)
  | ack (index : Nat)
  | stop (reason : Stop)
  | idle
  deriving Repr, DecidableEq

private def dispatch : Command → Json
  | .finish i => tag "Finish" (report i)
  | .ack n => tag "Ack" (number n)
  | .stop r => tag (stopName r)
  | .idle => tag "Idle"

private def commands : List Command :=
  let inputs := [[], [1], [1,2], [1,1], [2]].flatMap fun ds =>
    [ordinary .absent ds, ordinary .empty ds, ordinary .populated ds,
      ordinary .populated ds true]
  inputs.map Command.finish ++ [.ack 0, .ack 1, .stop .cancel, .stop .deadline, .stop .failure, .idle]

private def move (s : Replay) (i : Input) (e : Event) : Option (Replay × Reply) := do
  let c ← step i s.state e
  return (⟨i, c.state, s.sent ++ c.emitted.toList⟩, c.reply)

private def transition (s : Replay) : Command → Option (Replay × Reply)
  | .finish i => if s.state == .analyzing then move s i .finish else none
  | .ack n => move s s.input (.ack n)
  | .stop r => move s s.input (.stop r)
  | .idle => if s.state != .analyzing && s.sent.isEmpty then some (s, .accepted) else none

private def snapshot (s : Replay) (r : Reply) : Json :=
  Json.mkObj [("phase", tag (phase s.state)), ("analysis", report s.input),
    ("issued", toJson (s.sent.map number)), ("acknowledged", number (s.state.acknowledged s.input)),
    ("exit", number (s.state.exit s.input)), ("result", tag (result r))]

private def protocol : Protocol Replay Command Reply :=
  { name := "AnalysisDiagnostics", stem := "analysis_diagnostics", start := {},
    accepted := .accepted, commands, dispatch, snapshot, step := transition }

def check (dir : System.FilePath) : IO UInt32 := do
  let two := Command.finish (ordinary .populated [1,2])
  let repeated := Command.finish (ordinary .populated [1,1])
  let histories ← IO.ofExcept (← protocol.checkFiles dir [
    ("fifoStep_0", [two, .ack 0, .ack 1]),
    ("repeatedStep_0", [.finish (ordinary .empty [1,1]), .ack 0, .ack 1]),
    ("truncatedStep_0", [.finish (ordinary .populated [2] true), .ack 0]),
    ("noSpoolStep_0", .finish (ordinary .absent []) :: List.replicate 11 .idle),
    ("cancelStep_0", [two, .ack 0, .stop .cancel]),
    ("failureStep_0", [two, .stop .failure]),
    ("deadlineStep_0", [repeated, .ack 0, .stop .deadline]),
    ("secondFailureStep_0", [repeated, .ack 0, .stop .failure])])
  let count := (histories.map (·.inputs.length)).sum
  IO.println s!"checked {histories.length} analysis diagnostic histories, {count} transitions"
  return 0

def sensitivity : IO UInt32 := do
  let i := ordinary .populated [1,2]
  let row := fun n e => protocol.row n (dispatch e)
  let first := Replay.mk i (.warning 0) [1]
  let second := Replay.mk i (.warning 1) [1,2]
  let stopped := { second with state := .stopped 1 .deadline }
  let start := #[protocol.initial, row 1 (.finish i) first .accepted]
  let waiting := start.push (row 2 (.ack 0) second .accepted)
  let expired := waiting.push (row 3 (.stop .deadline) stopped .accepted)
  unless (protocol.replay (expired.push (row 4 (.ack 1) stopped .late))).isOk do
    IO.eprintln "valid interrupted diagnostic history rejected"
    return 2
  let variants := [
    ("bypass_second", start.push (row 2 (.ack 0) ⟨i, .released .read, [1]⟩ .accepted)),
    ("replace_warning", start.push (row 2 (.ack 0) { second with sent := [1,1] } .accepted)),
    ("repeat_advances", waiting.push (row 3 (.ack 0) ⟨i, .released .read, [1,2]⟩ .accepted)),
    ("old_ack_retires", expired.push (row 4 (.ack 0) stopped .late)),
    ("expired_completes", expired.push (row 4 (.ack 1) stopped .duplicate))]
  for (name, rows) in variants do
    if (protocol.replay rows).isOk then
      IO.eprintln s!"accepted invalid diagnostic history {name}"
      return 2
    IO.println s!"{name}_detected=true"
  return 0

end HoiminOracle.AnalysisDiagnostics.ITF
