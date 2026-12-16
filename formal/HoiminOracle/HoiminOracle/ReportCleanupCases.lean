import HoiminOracle.ReportCleanup

namespace HoiminOracle.ReportCleanup.Cases

open Lean (Json toJson)
open WorkerSettlement.Recovery.Interrupt.Scheduler

def plans : List Plan :=
  [.clean, .retry, .retain, .dropRetry, .dropRetain,
   .directory .rename false, .directory .rename true, .directory .link false, .directory .link true,
   .directory .retry false, .directory .retry true]

def schedules (p : Plan) : List Trial :=
  (ReceiptCases.trials.filter (·.point == .install)).map fun t =>
    ⟨p, t.cancel, t.late, t.occupied, t.complete, t.commit⟩

def trials := plans.flatMap schedules

theorem exhaustive (t : Trial) : t ∈ trials := by
  apply List.mem_flatMap.mpr
  refine ⟨t.plan, ?_, List.mem_map.mpr ⟨t.waiter, ?_, rfl⟩⟩
  · cases t.plan <;> (try rename_i r b; cases r <;> cases b) <;> simp [plans]
  · exact List.mem_filter.mpr ⟨ReceiptCases.exhaustive t.waiter, rfl⟩

private theorem projected (p : Plan) : (schedules p).all agrees = true := by
  cases p <;> (try rename_i r b; cases r <;> cases b) <;> decide +kernel

theorem projection (t : Trial) : agrees t = true := by
  obtain ⟨p, _, h⟩ := List.mem_flatMap.mp (exhaustive t)
  exact List.all_eq_true.mp (projected p) t h

inductive Change | none | doubleCharge | forgetCharge | skipRetry | hideWarning |
    warnLate | delayPublication | reverseErrors | failSave | forgetDirectory | replaceFirst | keepFile
  deriving Repr, DecidableEq

private def expected (t : Trial) (change : Change) : Json :=
  let w := t.waiter
  let next := DiskGuard.resumeAfterDelivery w.stored t.complete
  let paused := t.plan.paused w.installed 1
  let done := t.plan.final w.installed 1
  let errors := match change with
    | .hideWarning => if t.plan.retryOK then t.errors.filter (· != "report.archive.cleanup_failed")
        else t.errors
    | .warnLate => if t.late && t.plan.failure then t.errors ++ ["report.archive.cleanup_failed"]
        else t.errors
    | .reverseErrors => t.errors.reverse
    | _ => t.errors
  let exit := if change == .failSave && t.plan.failure then some 2 else w.shellExit
  let retained := (t.plan.finish w.installed 1).directory &&
    !(t.plan.removing && change == .forgetDirectory)
  let error := match t.plan.error with
    | .ok => "ok"
    | .file => if t.plan.blocked && (change == Change.replaceFirst) then "directory" else "file"
    | .directory => "directory"
  let extra := if t.plan.removing then
    [("directory", Json.mkObj [("retained", toJson retained), ("error", toJson error),
      ("named_at_pause", toJson (paused.named || change == .keepFile))])]
    else []
  Json.mkObj [
    ("worker", toJson (if t.worker.1 then "saved" else "refused")),
    ("exit_code", toJson exit), ("archive_exit", toJson w.returned.override),
    ("archive_error", toJson errors), ("diagnostic", toJson t.printed),
    ("retained", toJson (t.late || retained)),
    ("published_at_return", toJson (w.installed && (change != .delayPublication || !t.late))),
    ("published", toJson w.installed), ("complete", toJson w.stored.complete),
    ("finished", toJson w.stored.finished),
    ("cleanup", Json.mkObj (extra ++ [("failed", toJson t.worker.2),
      ("charged_at_pause", toJson (paused.charged != 0 || change == .doubleCharge)),
      ("named", toJson (if change == .skipRetry then t.plan.unlinkFails else done.named)),
      ("charged", toJson (done.charged != 0 && change != .forgetCharge))])),
    ("resume", Json.mkObj [("resumes_prior", toJson next.resumesPrior),
      ("executes_more", toJson next.executesMore)])]

def sensitivity : IO UInt32 := do
  for change in [Change.doubleCharge, .forgetCharge, .skipRetry, .hideWarning,
      .warnLate, .delayPublication, .reverseErrors, .failSave, .forgetDirectory,
      .replaceFirst, .keepFile] do
    let n := (trials.filter fun t => expected t change != expected t .none).length
    IO.println s!"{repr change} detected in {n} histories"
    if n == 0 then return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  for t in trials do
    let point := match t.plan with
      | .clean => "clean"
      | .retry => "retry"
      | .retain => "retain"
      | .dropRetry => "drop_retry"
      | .dropRetain => "drop_retain"
      | .directory .rename _ => "directory_rename"
      | .directory .link _ => "directory_link"
      | .directory .retry _ => "directory_retry"
    let extra := if t.plan.removing then [("directory_blocked", toJson t.plan.blocked)] else []
    let doc := Json.mkObj (extra ++ [("schema", toJson 1), ("point", toJson point),
      ("cancel", toJson t.cancel), ("late", toJson t.late), ("occupied", toJson t.occupied),
      ("complete", toJson t.complete), ("commit", toJson t.commit), ("expected", expected t .none)])
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale cleanup corpus: {path}"
    return 1
  IO.println s!"cleanup: {trials.length} histories"
  return 0

end HoiminOracle.ReportCleanup.Cases
