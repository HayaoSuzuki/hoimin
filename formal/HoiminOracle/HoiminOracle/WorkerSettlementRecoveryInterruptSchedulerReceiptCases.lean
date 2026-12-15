import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceipt
import Lean.Data.Json

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptCases

open Lean (Json toJson)
open Receipt (Trial Point)
open HoiminOracle.DiskGuard (resumeAfterDelivery)

def trials : List Trial :=
  [Point.readback, .install, .fallback].flatMap fun point =>
  [false, true].flatMap fun cancel =>
  [false, true].flatMap fun late =>
  [false, true].flatMap fun occupied =>
  [false, true].flatMap fun complete =>
  [false, true].map fun commit => ⟨point, cancel, late, occupied, complete, commit⟩

theorem exhaustive (t : Trial) : t ∈ trials := by
  rcases t with ⟨point, cancel, late, occupied, complete, commit⟩
  unfold trials
  simp only [List.mem_flatMap, List.mem_map]
  refine ⟨point, ?_, cancel, ?_, late, ?_, occupied, ?_, complete, ?_, commit, ?_, rfl⟩
  · cases point <;> simp
  · cases cancel <;> simp
  · cases late <;> simp
  · cases occupied <;> simp
  · cases complete <;> simp
  · cases commit <;> simp

private def diagnostic : Receipt.Result → Option String
  | .saved => none
  | .unconfirmed _ => some "report.archive.install_unconfirmed"
  | _ => some "report.archive.save_failed"

inductive Change | none | releaseEarly | installAfterRead | retractInstall | rewriteExit |
  interruptWins | overwrite | rollback | ignoreExpiry | alwaysPrint | reuseAdmission | misclassifyStop
  deriving DecidableEq, Repr

private def expected (t : Trial) (change : Change) : Json :=
  let next := resumeAfterDelivery t.stored t.complete
  let installed := match change with
    | .installAfterRead => if t.point == .readback then !t.occupied else t.installed
    | .reuseAdmission => if t.point == .fallback then !t.occupied else t.installed
    | .retractInstall => t.installed && !t.late
    | .overwrite => (Receipt.Trial.installed { t with occupied := false })
    | _ => t.installed
  let worker := if t.blocked && change != .misclassifyStop then "timeout"
    else if t.installed then "saved" else "refused"
  let exit := match change with
    | .rewriteExit => Archive.combine (if t.closeExpired then none else t.stored.exitCode)
        t.receipt.override
    | .interruptWins => if t.cancel then some 130 else t.shellExit
    | .ignoreExpiry => t.exitCode
    | _ => t.shellExit
  Json.mkObj [
    ("worker", toJson worker), ("exit_code", toJson exit), ("archive_exit", toJson t.returned.override),
    ("archive_error", toJson (diagnostic t.returned)),
    ("diagnostic", toJson (if t.closeExpired && change != .alwaysPrint then none
      else diagnostic t.returned)),
    ("retained", toJson (t.late && change != .releaseEarly)),
    ("published_at_return", toJson (!t.late && t.installed)),
    ("published", toJson installed), ("complete", toJson t.stored.complete),
    ("finished", toJson (t.stored.finished && (change != .rollback || installed))),
    ("resume", Json.mkObj [("resumes_prior", toJson next.resumesPrior),
      ("executes_more", toJson next.executesMore)])]

def sensitivity : IO UInt32 := do
  for change in [Change.releaseEarly, .installAfterRead, .retractInstall, .rewriteExit,
      .interruptWins, .overwrite, .rollback, .ignoreExpiry, .alwaysPrint, .reuseAdmission, .misclassifyStop] do
    let n := (trials.filter fun t => expected t change != expected t .none).length
    IO.println s!"{repr change} detected in {n} histories"
    if n == 0 then return 1
  return 0

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  for t in trials do
    let point := match t.point with
      | .readback => "readback"
      | .install => "install"
      | .fallback => "fallback"
    let doc := Json.mkObj [("schema", toJson 1), ("point", toJson point),
      ("cancel", toJson t.cancel), ("late", toJson t.late), ("occupied", toJson t.occupied),
      ("complete", toJson t.complete), ("commit", toJson t.commit), ("expected", expected t .none)]
    output := output ++ doc.compress ++ "\n"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale receipt corpus: {path}"
    return 1
  IO.println s!"receipt: {trials.length} histories"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptCases
