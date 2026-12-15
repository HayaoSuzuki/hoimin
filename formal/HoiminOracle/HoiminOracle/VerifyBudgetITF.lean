import HoiminOracle.VerifyBudgetGate
import HoiminOracle.TransitionTrace

namespace HoiminOracle.TopBudgetProjection.Gate.ITF
open Lean (Json)
open TransitionTrace

-- Same setup as waiting_for_top_budget_observation in hoimin-core.
def fixture : Input :=
  { selected := 30, jobs := 1, plannedTotalTimeout := 300 * ticksPerSecond,
    baseline := 17 * ticksPerSecond, timeoutMode := .auto, remaining := 0,
    durationMax, ticksPerSecond }

private def capacity := (project fixture).projectedCapacity
private def below := Event.observe (capacity - 1)
private def equal := Event.observe capacity
private def above := Event.observe (capacity + 1)

def commands : List Event :=
  [.observe 0, below, equal, above, .ack, .stop .cancel, .stop .deadline, .stop .failure]

def dispatch : Event → Json
  | .observe n => tag "Observe" (number n)
  | .ack => tag "Ack"
  | .stop .deadline => tag "Deadline"
  | .stop .cancel => tag "Cancel"
  | .stop .failure => tag "FailRequest"
  | .stop .baselineFailure => tag "FailOutput"

def fields (s : State) : List (String × Json) :=
  let (phase, observation, warning, remaining, code) := match s with
    | .observing => ("Observing", "Pending", "Absent", 0, 0)
    | .warning n => ("Warning", "Completed", "Pending", n, 0)
    | .analyzing n warned =>
      ("Analyzing", "Completed", if warned then "Completed" else "Absent", n, 0)
    | .stopped reason seen =>
      let (phase, code) := match reason with
        | .failure | .baselineFailure => ("ReportingFailure", 2)
        | .cancel => ("Verifying", 130)
        | .deadline => ("Verifying", 4)
      let closed := if reason == Stop.failure then "Completed" else "Retired"
      (phase, if seen.isSome then "Completed" else closed,
        if seen.isSome then closed else "Absent", seen.getD 0, code)
  [("phase", tag phase), ("observation", tag observation), ("warning", tag warning),
    ("remaining", number remaining), ("exit", number code)]

def result : Reply → Json
  | .accepted => tag "Accepted" | .late => tag "Late" | .duplicate => tag "Duplicate"

private def snapshot (s : State) (reply : Reply) : Json :=
  Json.mkObj (("result", result reply) :: fields s)

private def gate : Protocol State Event Reply :=
  { name := "VerifyBudgetGate", stem := "verify_budget_gate", start := .observing,
    accepted := .accepted, commands, dispatch, snapshot, step := step fixture }

def check (dir : System.FilePath) : IO UInt32 :=
  gate.check dir [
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

def sensitivity : IO UInt32 := do
  let initial := gate.initial
  let row := gate.row
  let replay := gate.replay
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
