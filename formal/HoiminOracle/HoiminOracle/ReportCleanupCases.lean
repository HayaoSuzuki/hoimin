import HoiminOracle.ReportCleanup

namespace HoiminOracle.ReportCleanup.Cases

open Lean (Json toJson)
open WorkerSettlement.Recovery.Interrupt.Scheduler

def trials : List Trial :=
  [Plan.clean, .retry, .retain, .dropRetry, .dropRetain].flatMap fun p =>
    (ReceiptCases.trials.filter (·.point == .install)).map fun t =>
      ⟨p, t.cancel, t.late, t.occupied, t.complete, t.commit⟩

theorem exhaustive (t : Trial) : t ∈ trials := by
  apply List.mem_flatMap.mpr
  refine ⟨t.plan, ?_, List.mem_map.mpr ⟨t.waiter, ?_, rfl⟩⟩
  · cases t.plan <;> simp
  · exact List.mem_filter.mpr ⟨ReceiptCases.exhaustive t.waiter, rfl⟩

theorem projection (t : Trial) : agrees t = true := by
  have checked : trials.all agrees = true := by decide +kernel
  exact List.all_eq_true.mp checked t (exhaustive t)

inductive Change | none | doubleCharge | forgetCharge | skipRetry | hideWarning |
    warnLate | delayPublication | reverseErrors | failSave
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
  Json.mkObj [
    ("worker", toJson (if w.installed then "saved" else "refused")),
    ("exit_code", toJson exit), ("archive_exit", toJson w.returned.override),
    ("archive_error", toJson errors), ("diagnostic", toJson t.printed),
    ("retained", toJson (if t.late then paused.named else done.named)),
    ("published_at_return", toJson (w.installed && (change != .delayPublication || !t.late))),
    ("published", toJson w.installed), ("complete", toJson w.stored.complete),
    ("finished", toJson w.stored.finished),
    ("cleanup", Json.mkObj [("failed", toJson t.plan.failure),
      ("charged_at_pause", toJson (paused.charged != 0 || change == .doubleCharge)),
      ("named", toJson (if change == .skipRetry then t.plan.failure else done.named)),
      ("charged", toJson (done.charged != 0 && change != .forgetCharge))]),
    ("resume", Json.mkObj [("resumes_prior", toJson next.resumesPrior),
      ("executes_more", toJson next.executesMore)])]

def sensitivity : IO UInt32 := do
  for change in [Change.doubleCharge, .forgetCharge, .skipRetry, .hideWarning,
      .warnLate, .delayPublication, .reverseErrors, .failSave] do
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
    let doc := Json.mkObj [("schema", toJson 1), ("point", toJson point),
      ("cancel", toJson t.cancel), ("late", toJson t.late), ("occupied", toJson t.occupied),
      ("complete", toJson t.complete), ("commit", toJson t.commit), ("expected", expected t .none)]
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale cleanup corpus: {path}"
    return 1
  IO.println s!"cleanup: {trials.length} histories"
  return 0

end HoiminOracle.ReportCleanup.Cases
