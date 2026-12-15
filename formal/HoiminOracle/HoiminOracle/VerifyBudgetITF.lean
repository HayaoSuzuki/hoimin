import HoiminOracle.VerifyBudgetGate
import Lean.Data.Json

namespace HoiminOracle.TopBudgetProjection.Gate.ITF
open Lean (Json toJson)

-- Same setup as waiting_for_top_budget_observation in hoimin-core.
private def fixture : Input :=
  { selected := 30, jobs := 1, plannedTotalTimeout := 300 * ticksPerSecond,
    baseline := 17 * ticksPerSecond, timeoutMode := .auto, remaining := 0,
    durationMax, ticksPerSecond }

private def capacity := (project fixture).projectedCapacity
private def below := Event.observe (capacity - 1)
private def equal := Event.observe capacity
private def above := Event.observe (capacity + 1)

private def commands : List Event :=
  [.observe 0, below, equal, above, .ack, .stop .cancel, .stop .deadline, .stop .failure]

private def variableName (field : String) := "VerifyBudgetGate::VerifyBudgetGateModel::" ++ field

private def number (n : Nat) : Json := Json.mkObj [("#bigint", .str (toString n))]

private def tag (name : String) (value : Json := Json.mkObj [("#tup", .arr #[])]) : Json :=
  Json.mkObj [("tag", .str name), ("value", value)]

private def dispatch : Event → Json
  | .observe n => tag "Observe" (number n)
  | .ack => tag "Ack"
  | .stop .deadline => tag "Deadline"
  | .stop .cancel => tag "Cancel"
  | .stop .failure => tag "FailRequest"

private def snapshot (s : State) (reply : Reply) : Json :=
  let (phase, observation, warning, remaining, code) := match s with
    | .observing => ("Observing", "Pending", "Absent", 0, 0)
    | .warning n => ("Warning", "Completed", "Pending", n, 0)
    | .analyzing n warned =>
      ("Analyzing", "Completed", if warned then "Completed" else "Absent", n, 0)
    | .stopped reason seen =>
      let (phase, code) := match reason with
        | .failure => ("ReportingFailure", 2)
        | .cancel => ("Verifying", 130)
        | .deadline => ("Verifying", 4)
      let closed := if reason == Stop.failure then "Completed" else "Retired"
      (phase, if seen.isSome then "Completed" else closed,
        if seen.isSome then closed else "Absent", seen.getD 0, code)
  let result := match reply with
    | .accepted => "Accepted" | .late => "Late" | .duplicate => "Duplicate"
  Json.mkObj [("phase", tag phase), ("observation", tag observation), ("warning", tag warning),
    ("remaining", number remaining), ("exit", number code), ("result", tag result)]

private def row (index : Nat) (command : Json) (s : State) (reply : Reply) : Json :=
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]),
    (variableName "dispatch", command), (variableName "s", snapshot s reply)]

private def initial := row 0 (tag "Init") .observing .accepted

-- The command is the only input taken from each row. Never resume from
-- the expected snapshot, even after a rejected callback.
private structure History where
  finalState : State
  inputs : List (State × Event)

private def replay (rows : Array Json) : Except String History := do
  unless rows[0]? == some initial do throw "wrong initial budget state"
  let mut state := State.observing
  let mut events := #[]
  for actual in rows[1:] do
    let index := events.size + 1
    let command ← actual.getObjVal? (variableName "dispatch")
    let some e := commands.find? (fun e => dispatch e == command)
      | throw s!"unexpected command at {index}: {command.compress}"
    let some (next, reply) := step fixture state e
      | throw s!"disabled command at {index}: {repr e} in {repr state}"
    let expected := row index command next reply
    unless expected == actual do
      throw s!"state {index} after {repr e}: expected {expected.compress}, got {actual.compress}"
    events := events.push (state, e)
    state := next
  return ⟨state, events.toList⟩

-- Named scenarios fix the accepted commands. Rejected callbacks may
-- occur anywhere, but their effects and replies are checked by replay.
private def schedules : List (String × List Event) :=
  (List.range 4).map (fun n => (toString n, [])) ++ [
    ("belowStep_0", [below, .ack]),
    ("equalStep_0", [equal]),
    ("aboveStep_0", [above]),
    ("zeroStep_0", [.observe 0, .ack]),
    ("cancelWarningStep_0", [.observe 0, .stop .cancel]),
    ("deadlineWarningStep_0", [below, .stop .deadline]),
    ("failWarningStep_0", [.observe 0, .stop .failure]),
    ("cancelBelowStep_0", [below, .stop .cancel]),
    ("deadlineZeroStep_0", [.observe 0, .stop .deadline]),
    ("failBelowStep_0", [below, .stop .failure]),
    ("cancelObservationStep_0", [.stop .cancel]),
    ("deadlineObservationStep_0", [.stop .deadline]),
    ("failObservationStep_0", [.stop .failure])]

private def checkTrace (source : String) (required : List Event) : Except String History := do
  let doc ← Json.parse source
  let .arr rows ← doc.getObjVal? "states" | throw "expected states"
  unless doc == Json.mkObj [
      ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
      ("vars", toJson [variableName "s", variableName "dispatch"]), ("states", .arr rows)] do
    throw "wrong budget trace envelope"
  let history ← replay rows
  unless history.inputs.length == (if required.isEmpty then 24 else 12) &&
      (required.isEmpty || history.finalState.accepted == required) do
    throw s!"wrong budget schedule ending in {repr history.finalState}"
  return history

-- Each trace starts at observing. Include final states as well as sources,
-- so ending a trace on the first visit to a state cannot hide missing edges.
-- Dispatch and reply are observations, not part of the next input state.
private def checkCoverage (histories : List History) : Except String (Nat × Nat) := do
  let inputs := (histories.flatMap (·.inputs)).eraseDups
  let states := (State.observing :: histories.map (·.finalState) ++ inputs.map Prod.fst).eraseDups
  for s in states do
    for e in commands do
      if (step fixture s e).isSome && !inputs.contains (s, e) then
        throw s!"missing budget transition: {repr s} with {repr e}"
  return (states.length, inputs.length)

def check (dir : System.FilePath) : IO UInt32 := do
  let files := schedules.map fun (name, required) => (s!"verify_budget_gate_{name}.itf.json", required)
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith "verify_budget_gate_" && name.endsWith ".itf.json" &&
        !(files.map Prod.fst).contains name then
      IO.eprintln s!"unregistered budget trace: {name}"
      return 1
  let mut histories := []
  for (name, required) in files do
    match checkTrace (← IO.FS.readFile (dir / name)) required with
    | .error reason =>
      IO.eprintln s!"{name}: {reason}"
      return 1
    | .ok history => histories := history :: histories
  let count := (histories.map (·.inputs.length)).sum
  match checkCoverage histories with
  | .error reason =>
    IO.eprintln reason
    return 1
  | .ok (states, inputs) =>
    IO.println s!"checked {files.length} budget traces, {count} transitions, {states} states, {inputs} distinct state/input pairs"
  return 0

def sensitivity : IO UInt32 := do
  let n := capacity - 1
  let waiting := #[initial, row 1 (dispatch below) (.warning n) .accepted]
  let stopped := waiting.push (row 2 (dispatch (.stop .deadline)) (.stopped .deadline (some n)) .accepted)
  let late := row 3 (dispatch .ack) (.stopped .deadline (some n)) .late
  unless (replay (stopped.push late)).isOk do
    IO.eprintln "valid deadline control rejected"
    return 2
  let variants := [
    ("warn_at_equality", #[initial, row 1 (dispatch equal) (.warning capacity) .accepted]),
    ("bypass_warning", #[initial, row 1 (dispatch below) (.analyzing n false) .accepted]),
    ("replace_observation", waiting.push (row 2 (dispatch above) (.analyzing (capacity+1) false) .duplicate)),
    ("reopen_after_deadline", stopped.push (row 3 (dispatch .ack) (.analyzing n true) .accepted)),
    ("complete_retired_warning", stopped.push
      (row 3 (dispatch .ack) (.stopped .deadline (some n)) .duplicate))]
  for (name, rows) in variants do
    if (replay rows).isOk then
      IO.eprintln s!"accepted invalid budget history: {name}"
      return 2
    IO.println s!"{name}_detected=true"
  return 0

end HoiminOracle.TopBudgetProjection.Gate.ITF
