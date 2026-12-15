import HoiminOracle.AnalysisScan
import HoiminOracle.AnalysisDiagnosticITF

namespace HoiminOracle.AnalysisDiagnostics.Scan.Trace
open Lean (Json toJson)
open TransitionTrace

-- The two-target Quint fixture has no warnings and one selected ID
-- in explicit mode. Its target numbers start at one.
private abbrev Snapshot := Option (Selection × Cursor)

private inductive Command
  | start (mode : Selection)
  | send (action : Action)
  deriving Repr, DecidableEq

private def modeTag : Selection → Json
  | .ordinary => tag "Ordinary"
  | .selected => tag "Explicit"
  | .emptySelection => tag "EmptySelection"

private def dispatch : Command → Json
  | .start mode => tag "Start" (modeTag mode)
  | .send .deadline => tag "Deadline"
  | .send (.report n sp tr) => tag "Finish" (Json.mkObj [
      ("target", number (n+1)), ("spool", tag (ITF.spool sp)), ("truncated", toJson tr)])

private def commands : List Command :=
  [.start .ordinary, .start .selected, .send .deadline] ++
  [0, 1].flatMap fun k =>
  [Spool.absent, .empty, .populated].flatMap fun sp =>
  [false, true].filterMap fun tr =>
    if k == 1 || tr || sp == .absent then some (.send (.report k sp tr)) else none

private def move : Snapshot → Command → Option (Snapshot × Reply)
  | none, .start mode => some (some (mode, {}), .accepted)
  | some (mode, s), .send a => do
    let (next, reply) ← step 2 mode s a
    return (some (mode, next), reply)
  | _, _ => none

private def phaseName : Phase → String
  | .analyzing => "Analyzing"
  | .reading => "Reading"
  | .verifying => "Verifying"
  | .expired => "Stopped"

private def snapshot (state : Snapshot) (reply : Reply) : Json :=
  let (mode, s) := state.getD (.ordinary, {})
  let completed := (List.range s.count).map fun n => number (n + 1)
  Json.mkObj [("mode", modeTag mode), ("result", tag (ITF.result reply)),
    ("phase", tag (if state.isSome then phaseName s.phase else "Ready")),
    ("target", number (if state.isSome then s.index + 1 else 0)),
    ("completed", Json.mkObj [("#set", toJson completed)]), ("truncated", toJson s.truncated),
    ("exit", number (if s.truncated || s.phase == .expired then 4 else 0))]

private def protocol : Protocol Snapshot Command Reply :=
  { name := "AnalysisSpool", stem := "analysis_spool", start := none,
    accepted := .accepted, commands, dispatch, snapshot, step := move }

private def finish (k : Nat) (sp : Spool) (cut := false) : Command := .send (.report k sp cut)

def check (dir : System.FilePath) : IO UInt32 := do
  let first := finish 0 .absent
  let cut := finish 0 .populated true
  let valid := finish 1 .populated
  let histories ← IO.ofExcept (← protocol.checkFiles dir [
    ("ordinaryTruncatedStep_0", [.start .ordinary, cut]),
    ("explicitTruncatedStep_0", [.start .selected, cut]),
    ("ordinaryEmptyStep_0", [.start .ordinary, first, finish 1 .empty]),
    ("ordinaryNoSpoolStep_0", [.start .ordinary, first, finish 1 .absent]),
    ("explicitRetryStep_0", [.start .selected, first, valid]),
    ("deadlineStep_0", [.start .selected, first, .send .deadline])])
  -- The accepted subsequence alone would miss both rejected reports.
  let retry := [Command.start .selected, first, finish 1 .absent, finish 1 .empty, valid]
  unless histories.any (fun h => (h.inputs.take retry.length).map Prod.snd == retry) do
    IO.eprintln "missing spool and candidate errors before the corrected report"
    return 1
  let count := (histories.map (·.inputs.length)).sum
  IO.println s!"checked {histories.length} analysis spool histories, {count} transitions"
  return 0

def sensitivity : IO UInt32 := do
  let row := fun n e s r => protocol.row n (dispatch e) (some (.selected, s)) r
  let first := finish 0 .absent
  let next : Cursor := { index := 1 }
  let stopped : Cursor := { next with phase := .expired }
  let start := #[protocol.initial, row 1 (.start .selected) {} .accepted]
  let waiting := start.push (row 2 first next .accepted)
  let expired := waiting.push (row 3 (.send .deadline) stopped .accepted)
  let valid := (expired.push (row 4 first stopped .duplicate)).push
    (row 5 (finish 1 .populated) stopped .late)
  unless (protocol.replay valid).isOk do
    IO.eprintln "valid interrupted scan rejected"
    return 2
  let variants := [
    ("skip_target", start.push (row 2 (finish 1 .populated) ⟨1, .reading, false⟩ .accepted)),
    ("empty_as_absent", waiting.push (row 3 (finish 1 .empty) next (.invalid .missingSpool))),
    ("lost_completion", expired.push (row 4 first stopped .late)),
    ("expired_as_done", expired.push (row 4 (finish 1 .populated) stopped .duplicate))]
  for (name, rows) in variants do
    if (protocol.replay rows).isOk then
      IO.eprintln s!"accepted invalid scan {name}"
      return 2
    IO.println s!"{name}_detected=true"
  return 0

end HoiminOracle.AnalysisDiagnostics.Scan.Trace
