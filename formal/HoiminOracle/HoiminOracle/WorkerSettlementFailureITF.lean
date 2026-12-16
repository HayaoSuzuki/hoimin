import HoiminOracle.WorkerSettlementFailure
import HoiminOracle.TransitionTrace

namespace HoiminOracle.WorkerSettlement.Failure.ITF
open Lean (Json toJson)
open TransitionTrace (Protocol History number tag)

-- WorkerFailure begins after admission. It hands control back on the
-- next read. A failed request may be retried arbitrarily often.
private def plan : Stream.Plan := { session := false, jobs := 1, total := 1 }

private structure Replay where
  original : Stream.State
  recovery : Option State := none
  -- Quint Idle republishes the previous result, including Duplicate.
  duplicate : Bool := false
  deriving Repr, DecidableEq

private def initial : Replay :=
  { original := Stream.load plan (Stream.initial plan) 0 }

private inductive Command
  | ack | fail (kind : Kind) | retryFailed | idle
  deriving Repr, DecidableEq

private inductive Verdict | accepted | duplicate
  deriving Repr, DecidableEq

private def handoff (s : Stream.State) := s.slots == [.reading]

private def step (r : Replay) (cmd : Command) : Option (Replay × Verdict) :=
  match r.recovery, cmd with
  | none, .ack => do
    guard (!handoff r.original)
    let t ← Stream.transition plan r.original (.reply 0 .killed)
    return ({ original := t }, .accepted)
  | none, .fail kind => do
    let [w] := r.original.team.workers | none
    guard (w.stage < 5 && enabled r.original 0 kind)
    return ({ r with recovery := some (start false r.original kind) }, .accepted)
  | some a, .ack => do
    let b ← respond false a
    return ({ r with recovery := some b, duplicate := false }, .accepted)
  | some _, .retryFailed => do
    guard (retry r.original 0 0 == some .duplicate)
    return ({ r with duplicate := true }, .duplicate)
  | a, .idle => do
    guard (a.elim (handoff r.original) (fun t => request t == .done))
    return (r, .accepted)
  | _, _ => none

private def kindTag : Kind → Json
  | .effect => tag "EffectFailure"
  | .delivery => tag "DeliveryFailure"

private def dispatch : Command → Json
  | .ack => tag "Ack"
  | .fail k => tag "Fail" (kindTag k)
  | .retryFailed => tag "RetryFailed"
  | .idle => tag "Idle"

private def phase (r : Replay) (w : Team.Worker) : String :=
  match r.recovery with
  | none => match w.phase with
    | .applying => "Apply"
    | .starting => "Start"
    | .running => "Running"
    | .finishing _ => "Finish"
    | .resetting _ => "Reset"
    | .idle _ => "NextRead"
    | _ => "Invalid"
  | some a => match request a with
    | .drain => if w.log.starts == 0 then "ReplacementStart" else "ReplacementFinish"
    | .diagnostic => "Diagnostic"
    | .cleanup => "Cleanup"
    | .report => "Report"
    | .done => "Done"
    | _ => "Invalid"

private def snapshot (r : Replay) (_ : Verdict) : Json := Id.run do
  let workers := r.recovery.elim r.original.team.workers State.workers
  let [w] := workers | return .null
  let kind := match r.recovery with
    | some (.effect _) => some Kind.effect
    | some (.delivery ..) => some Kind.delivery
    | none => none
  let outcome := if w.log.executions.contains .killed then "Killed" else
    if kind == some .effect then "NotRun" else "Unclassified"
  let reported := match r.recovery with
    | some (.effect t) => t.mode == Team.Mode.report || t.mode == Team.Mode.done
    | _ => false
  return Json.mkObj [("phase", tag (phase r w)), ("failure", kind.elim (tag "NoFailure") kindTag),
    ("outcome", tag outcome), ("killed", number (w.log.counts.count .killed)),
    ("notRun", number (w.log.counts.count .notRun)), ("started", toJson (w.log.starts != 0)),
    ("report", toJson reported), ("result", tag (if r.duplicate then "Duplicate" else "Accepted"))]

private def protocol : Protocol Replay Command Verdict :=
  { name := "WorkerFailure", stem := "worker_failure", start := initial
    accepted := .accepted, dispatch, snapshot, step
    commands := [.ack, .fail .effect, .fail .delivery, .retryFailed, .idle] }

private def script (before : Nat) (k : Kind) (after : Nat) : List Command :=
  let path := List.replicate before Command.ack ++ [.fail k, .retryFailed] ++
    List.replicate after .ack
  path ++ List.replicate (12 - path.length) .idle

private def schedule (required : List Command) (h : History Replay Command) : Bool :=
  if required.isEmpty then h.inputs.length == 24
  else h.inputs.map Prod.snd == required

def check (dir : System.FilePath) : IO UInt32 := do
  let histories ← IO.ofExcept (← protocol.checkFiles dir [
    ("applyFailureStep_0", script 0 .effect 5),
    ("startFailureStep_0", script 1 .effect 5),
    ("runFailureStep_0", script 2 .effect 4),
    ("finishFailureStep_0", script 3 .effect 4),
    ("reportStartFailureStep_0", script 1 .delivery 2),
    ("reportFinishFailureStep_0", script 3 .delivery 2)] schedule)
  let total := (histories.map (·.inputs.length)).sum
  IO.println s!"checked {histories.length} WorkerFailure histories, {total} transitions"
  return 0

def sensitivity : IO UInt32 := do
  let finish := [Command.ack, .ack, .ack]
  protocol.detect "drop_failed_execution" (finish ++ [.fail .effect]) "outcome" (tag "NotRun")
  protocol.detect "duplicate_finish_count" (finish ++ [.fail .effect, .ack]) "killed" (number 2)
  protocol.detect "repeat_acknowledged_start" [.ack, .ack, .fail .effect]
    "phase" (tag "ReplacementStart")
  protocol.detect "count_before_replacement" [.fail .effect, .ack] "notRun" (number 1)
  protocol.detect "accept_failed_retry" [.fail .effect, .retryFailed] "result" (tag "Accepted")
  protocol.detect "lose_duplicate_on_idle" [.ack, .fail .delivery, .ack, .ack, .retryFailed, .idle]
    "result" (tag "Accepted")
  protocol.detect "discard_classified_count" (finish ++ [.fail .delivery]) "killed" (number 0)
  protocol.detect "final_report_after_delivery_failure" [.ack, .fail .delivery, .ack, .ack]
    "report" (.bool true)
  return 0

end HoiminOracle.WorkerSettlement.Failure.ITF
