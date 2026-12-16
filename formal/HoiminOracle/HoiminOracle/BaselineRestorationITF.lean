import HoiminOracle.BaselineRestoration
import HoiminOracle.TransitionTrace

namespace HoiminOracle.TopBudgetProjection.Restoration.ITF
open Lean (Json)
open TransitionTrace

private def phase : Phase → Json
  | .restoring => tag "Restoring"
  | .analyzing => tag "Analyzing"
  | .observing => tag "Observing"
  | .verifying => tag "Verifying"
  | .reportingFailure => tag "ReportingFailure"

private def dispatch : Event → Json
  | .reset => tag "Reset"
  | .output => tag "Output"
  | .wrongWorker => tag "WrongWorker"
  | .wrongKind => tag "WrongKind"
  | .stop .cancel => tag "Cancel"
  | .stop .deadline => tag "Deadline"
  | .stop .failReset => tag "FailReset"
  | .failOutput => tag "FailOutput"

private def snapshot (s : State) (reply : Reply) : Json :=
  let (reset, output, code) := match s with
    | .restoring b => ("Pending", if b then "Completed" else "Pending", 0)
    | .released b => ("Completed", if b then "Completed" else "Pending", 0)
    | .stopped r b =>
      let code := match r with
        | .cancel => 130 | .deadline => 4 | .failReset => 2
      (if r == Stop.failReset then "Completed" else "Retired",
        if b then "Completed" else "Retired", code)
    | .outputFailed => ("Retired", "Completed", 2)
  let result := match reply with
    | .accepted => "Accepted" | .late => "Late" | .duplicate => "Duplicate"
    | .workerMismatch => "WorkerMismatch" | .kindMismatch => "KindMismatch"
  Json.mkObj [("phase", phase (s.phase false)), ("orderedPhase", phase (s.phase true)),
    ("reset", tag reset), ("output", tag output), ("exit", number code),
    ("releases", number (s.decisions.count .reset)), ("result", tag result)]

private def restoration : Protocol State Event Reply :=
  { name := "BaselineRestoration", stem := "baseline_restoration", start := .restoring false,
    accepted := .accepted, dispatch, snapshot, step,
    commands := [.reset, .output, .wrongWorker, .wrongKind,
      .stop .cancel, .stop .deadline, .stop .failReset, .failOutput] }

def check (dir : System.FilePath) : IO UInt32 :=
  restoration.check dir [
    ("outputFirstStep_0", [.output, .reset]),
    ("resetFirstStep_0", [.reset, .output]),
    ("rejectionsStep_0", [.output, .reset]),
    ("failureStep_0", [.stop .failReset]),
    ("stopStep_0", [.stop .cancel]),
    ("deadlineStep_0", [.stop .deadline]),
    ("failOutputStep_0", [.failOutput]),
    ("outputFailureStep_0", [.output, .stop .failReset]),
    ("outputStopStep_0", [.output, .stop .cancel]),
    ("outputDeadlineStep_0", [.output, .stop .deadline])]

def sensitivity : IO UInt32 := do
  let initial := restoration.initial
  let row := restoration.row
  let replay := restoration.replay
  let reset := row 1 (dispatch .reset) (.released false) .accepted
  let deadline := row 1 (dispatch (.stop .deadline)) (.stopped .deadline false) .accepted
  unless (replay #[initial, reset, row 2 (dispatch .output) (.released true) .accepted]).isOk do
    IO.eprintln "valid reset-first control rejected"
    return 2
  let variants := [
    ("release_on_output", #[initial, row 1 (dispatch .output) (.released true) .accepted]),
    ("accept_wrong_worker", #[initial, row 1 (dispatch .wrongWorker) (.released false) .accepted]),
    ("release_twice", #[initial, reset, row 2 (dispatch .reset) (.released false) .accepted]),
    ("reuse_retired_reset", #[initial, deadline, row 2 (dispatch .reset) (.released false) .accepted])]
  for (name, rows) in variants do
    if (replay rows).isOk then
      IO.eprintln s!"accepted invalid restoration history: {name}"
      return 2
    IO.println s!"{name}_detected=true"
  return 0

end HoiminOracle.TopBudgetProjection.Restoration.ITF
