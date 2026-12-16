import HoiminOracle.ReportExportITF
import HoiminOracle.ReportCleanup

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptITF

-- The late installation example also has a CLI witness. Match the
-- internal waiter and disposition of the stage to the receipt model.
private def compareLate (suffix : String) (states : Array ReportExport.State) : Except String Unit := do
  unless suffix == "lateReceiptStep_0" do return
  let t : Receipt.Trial := ⟨.install, false, true, false, false, true⟩
  let some code := t.exitCode | throw "missing archive exit"
  unless states.size == 13 do throw "unexpected late receipt schedule"
  for (s, i) in states.zipIdx do
    let wait := if i < 11 then none else some code
    unless s.unconfirmed == wait && s.output.command.isNone do
      throw s!"wrong waiter observation at {i}"
    if i ≥ 10 then
      let done := i == 12 && t.installed
      unless s.output.run == .summary 4 &&
          s.operation == (if done then .idle else .installing) &&
          s.output.result == (if done then .saved else .pending) &&
          s.budget.staged == (if done then 0 else 1) &&
          s.budget.published == (if done then 1 else 0) do
        throw s!"wrong install handoff at {i}"

private def compare (suffix : String) (states : Array ReportExport.State) : Except String Unit := do
  if suffix == "removalCutoffStep_0" then
    let some run := ReportCleanup.project (.directory .rename true) false false true false
      | throw "directory removal projection failed"
    unless states.toList.drop (states.size - 2) == [run.paused, run.returned] &&
        run.returned == run.settled do throw "directory cutoff changed the archive"
    return
  let collision := suffix == "collisionCutoffStep_0"
  unless collision || suffix == "aliasCutoffStep_0" do return ← compareLate suffix states
  let trial : ReportCleanup.Trial :=
    ⟨if collision then .dropRetry else .retain, collision, true, collision, false, true⟩
  let some run := ReportCleanup.project trial.plan trial.complete trial.occupied trial.late trial.cancel
    | throw "cleanup projection failed"
  unless states.toList.drop (states.size - 3) == [run.paused, run.returned, run.settled] do
    throw s!"cleanup handoff disagrees with {repr trial}"

def check (dir : System.FilePath) : IO UInt32 := do
  HoiminOracle.ReportExport.ITF.check dir compare
  ReportExport.Receipts.audit
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptITF
