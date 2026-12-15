import HoiminOracle.WorkerSettlementResumeProofs
import HoiminOracle.TransitionTrace

namespace HoiminOracle.WorkerSettlement.Resume.ITF
open Lean (Json toJson)
open TransitionTrace (Protocol History number tag)
open ResultLifecycle (Status)

private def status : Option Status → Nat
  | none => 0
  | some .killed => 1
  | some .survived => 2
  | some .timeout => 3
  | some .outOfMemory => 4
  | some .processLimit => 5
  | some .error => 6
  | some .notRun => 7

private def stored : Source → Nat
  | .unknown | .cancelled none => 8
  | .miss row => status row
  | .hit h | .cancelled (some h) | .effect h | .delivery h => status (some h.status)

private def stage (s : State) : String :=
  match s.mode with
  | .lookup => "LookupPending"
  | .apply => "ApplyPending"
  | .output => if s.worker.log.starts == 0 then "StartPending" else "FinishPending"
  | .next => "NextCandidate"
  | .diagnostic => "DiagnosticPending"
  | .cleanup => "CleanupPending"
  | .report => "ReportPending"
  | .closeSession => "SessionPending"
  | .done => "Finished"

private def outcome (w : Team.Worker) : String :=
  match w.log.hits.head?, w.phase with
  | some .killed, _ => "CachedKilled"
  | some .survived, _ => "CachedSurvived"
  | none, .applying => "NoOutcome"
  | none, _ => "NotRun"

private def failure : Source → String
  | .effect _ => "EffectFailure"
  | .delivery _ => "DeliveryFailure"
  | _ => "NoFailure"

private def result : Verdict → String
  | .init => "init"
  | .accepted => "accepted"
  | .identity => "identity"
  | .retired => "retired"
  | .duplicate => "duplicate"

private def snapshot (s : State) (v : Verdict) : Json :=
  Json.mkObj [("stage", tag (stage s)), ("stored", number (stored s.source)),
    ("outcome", tag (outcome s.worker)), ("count", number s.worker.log.counts.length),
    ("cancelled", toJson (s.source.late == some true)), ("failure", tag (failure s.source)),
    ("lateChecked", toJson s.lateChecked), ("result", .str (result v))]

private def dispatch : Command → Json
  | .reply row ok =>
    tag "Reply" (Json.mkObj [("identityOk", toJson ok), ("status", number (status row))])
  | .ack => tag "Ack"
  | .cancel => tag "Cancel"
  | .fail delivery => tag "Fail" (toJson delivery)
  | .late => tag "Late"

private def statuses : List Status :=
  [.killed, .survived, .timeout, .outOfMemory, .processLimit, .error, .notRun]

private def protocol : Protocol State Command Verdict :=
  { name := "ResumeCandidate", stem := "resume_candidate", start := {}
    accepted := .accepted, initialReply := .init, dispatch, snapshot, step := transition
    commands := [.reply none true, .ack, .cancel, .fail false, .fail true, .late] ++
      statuses.flatMap fun st => [.reply (some st) false, .reply (some st) true] }

private def hit := Command.reply (some .survived) true

private def scripts : List (String × List Command) :=
  let tail := List.replicate 4 Command.ack
  [("reuseStep_0", [.reply (some .killed) true, .ack, .ack]),
   ("rerunStep_0", [.reply (some .killed) false, .reply (some .timeout) true]),
   ("cancelledLookupStep_0", [.cancel, .late, .ack, .ack]),
   ("cancelledStartStep_0", [hit, .cancel, .late, .ack, .ack]),
   ("cancelledFinishStep_0", [hit, .ack, .cancel, .ack, .late]),
   ("failedStartStep_0", [hit, .fail false, .late, .ack, .ack] ++ tail),
   ("failedFinishStep_0", [hit, .ack, .fail false, .late, .ack] ++ tail),
   ("reportIoStep_0", [hit, .ack, .fail true, .ack, .ack, .late])]

private def schedule (required : List Command) (h : History State Command) : Bool :=
  if required.isEmpty then h.inputs.length == 24 || (h.inputs.length < 24 &&
    protocol.commands.all fun e => (transition h.finalState e).isNone)
  else h.inputs.map Prod.snd == required

def check (dir : System.FilePath) : IO UInt32 := do
  let histories ← IO.ofExcept (← protocol.checkFiles dir scripts schedule)
  let count := (histories.map (·.inputs.length)).sum
  IO.println s!"checked {histories.length} ResumeCandidate histories, {count} transitions"
  return 0


private def rows (events : List Command) : Except String (Array Json) := do
  let mut history := #[protocol.initial]
  let mut state := protocol.start
  for e in events do
    let some (t, v) := transition state e | throw s!"disabled {repr e} in {repr state}"
    history := history.push (protocol.row history.size (dispatch e) t v)
    state := t
  return history

private def detect (name : String) (events : List Command) (field : String) (value : Json) :
    IO Unit := do
  let control ← IO.ofExcept (rows events)
  let _ ← IO.ofExcept (protocol.replay control)
  let key := "ResumeCandidate::ResumeCandidateModel::s"
  let state ← IO.ofExcept (control.back!.getObjVal? key)
  let changed := control.back!.setObjVal! key (state.setObjVal! field value)
  if (protocol.replay (control.set! (control.size - 1) changed)).isOk then
    throw (IO.userError s!"accepted mutation: {name}")
  IO.println s!"{name}_detected=true"

def sensitivity : IO UInt32 := do
  detect "accept_wrong_mutant" [.reply (some .killed) false] "result" (.str "accepted")
  detect "rerun_cache_hit" [hit] "stage" (tag "ApplyPending")
  detect "count_on_start" [hit, .ack] "count" (number 1)
  detect "drop_cancelled_hit" [hit, .cancel] "outcome" (tag "NotRun")
  detect "late_cancel_duplicate" [.cancel, .late] "result" (.str "duplicate")
  detect "late_failure_retired" [hit, .fail false, .late] "result" (.str "retired")
  detect "lose_replacement_count" [hit, .ack, .fail false, .ack] "count" (number 0)
  detect "count_abandoned_finish" [hit, .ack, .fail true] "count" (number 1)
  detect "report_after_io" [hit, .fail true, .ack, .ack] "stage" (tag "ReportPending")
  return 0

-- Keep distinct histories even when their replacement effects have the
-- same journal. The obsolete callback may belong to either output.
private def explore : Nat → State → Except String (List (List Command))
  | 0, _ => .error "unfinished resume exploration"
  | fuel+1, s => do
    let mut paths := []
    for e in protocol.commands do
      let some (t, v) := transition s e | continue
      -- Wrong identity is the only loop. Exercise each rejection once
      -- with a matching retry below, without unrolling arbitrary repeats.
      if v == .identity then continue
      for tail in ← explore fuel t do
        paths := (e :: tail) :: paths
    if paths.isEmpty then
      unless [.next, .apply, .done].contains s.mode do throw s!"deadlock: {repr s}"
      return [[]]
    return paths

private def retry (st : Status) : List Command :=
  [.reply (some st) false, .reply (some st) true] ++
    (if (reuse (some st)).isSome then [.ack, .ack] else [])

private def publicRow (row : Json) : Except String Json := do
  let key := "ResumeCandidate::ResumeCandidateModel::"
  return Json.mkObj [("s", ← row.getObjVal? (key ++ "s")),
    ("dispatch", ← row.getObjVal? (key ++ "dispatch"))]

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let paths ← IO.ofExcept (explore 12 protocol.start)
  let mut output := ""
  let mut histories := []
  for events in paths ++ statuses.map retry do
    let trace ← IO.ofExcept (rows events)
    histories := (← IO.ofExcept (protocol.replay trace)) :: histories
    let publicRows ← IO.ofExcept (trace.mapM publicRow)
    output := output ++ (Json.arr publicRows).compress ++ "\n"
  let (states, inputs) ← IO.ofExcept (protocol.checkCoverage histories)
  IO.println s!"resume: {histories.length} histories, {states} states, {inputs} distinct inputs"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker resume corpus: {path}"
    return 1
  return 0

end HoiminOracle.WorkerSettlement.Resume.ITF
