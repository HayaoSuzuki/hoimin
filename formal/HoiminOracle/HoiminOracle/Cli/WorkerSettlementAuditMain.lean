import HoiminOracle.ReportCleanupCases
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceiptCases
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceiptITF
import HoiminOracle.ReportExportTLC
import HoiminOracle.WorkerSettlementITF
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerArchiveCases
import HoiminOracle.WorkerSettlementFailureITF
import HoiminOracle.WorkerSettlementResumeITF
import HoiminOracle.WorkerSettlementProgress
import HoiminOracle.WorkerSettlementStreamGraph

namespace HoiminOracle.WorkerSettlement.Team.Audit
open Lean (Json toJson)

-- The Rust driver exposes pending worker effects while active and only
-- the head output during a stopped drain. Totals come from actual deltas.
private def snapshot (s : State) : Json :=
  let ws := s.workers
  let stages := if s.mode == .active then ws.map Worker.stage else []
  let drain := (pending s).head?.map fun n => (n, if needsStart s then 1 else 4)
  Json.mkObj [("mode", toJson s.mode.code), ("stages", toJson stages), ("drain", toJson drain),
    ("counts", toJson s.counts),
    ("started", toJson (ws.map fun w => w.log.starts != 0)),
    ("finished", toJson (ws.map fun w => !w.log.finishes.isEmpty))]

-- Deduplicate complete Lean states, never the smaller public projection.
-- Edges index the shared ITF command table and the destination node.
private def graph (session : Bool) : Except String (Json × Nat × Nat) := do
  let mut states := #[initial 2]
  let mut nodes := #[]
  let mut total := 0
  for i in [:10000] do
    let some s := states[i]? | break
    let mut edges := #[]
    for (cmd, input) in ITF.commands.zipIdx do
      let some t := transition session s cmd | continue
      let target := states.idxOf t
      if target == states.size then states := states.push t
      edges := edges.push (input, target)
    if edges.isEmpty && s.mode != .done then throw s!"deadlock: {repr s}"
    total := total + edges.size
    let replies := if s.mode == .active then
      some ([Cause.cancel, .deadline, .disk].map (stopCost session s)) else none
    nodes := nodes.push (Json.mkObj [("snapshot", snapshot s), ("exit", toJson s.exitCode),
      ("stop_replies", toJson replies), ("edges", toJson edges)])
  unless nodes.size == states.size do throw "incomplete worker graph"
  let doc := Json.mkObj [("session", toJson session), ("nodes", .arr nodes),
    ("commands", toJson (ITF.commands.map ITF.dispatch))]
  return (doc, nodes.size, total)

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  for session in [false,true] do
    let (doc, n, m) ← IO.ofExcept (graph session)
    output := output ++ doc.compress ++ "\n"
    IO.println s!"session={session}: {n} states, {m} transitions"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker settlement corpus: {path}"
    return 1
  return 0

end HoiminOracle.WorkerSettlement.Team.Audit

open HoiminOracle.WorkerSettlement.Team

namespace HoiminOracle.Cli.WorkerSettlementAuditMain

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => Audit.corpus path true
  | ["--check", path] => Audit.corpus path false
  | ["--output-stream", path] => HoiminOracle.WorkerSettlement.Stream.Graph.corpus path true
  | ["--check-stream", path] => HoiminOracle.WorkerSettlement.Stream.Graph.corpus path false
  | ["--output-resume", path] => HoiminOracle.WorkerSettlement.Resume.ITF.corpus path true
  | ["--check-resume", path] => HoiminOracle.WorkerSettlement.Resume.ITF.corpus path false
  | ["--output-scheduler", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases.corpus path true
  | ["--check-scheduler", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases.corpus path false
  | ["--output-final-write", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWriteCases.corpus path true
  | ["--check-final-write", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWriteCases.corpus path false
  | ["--output-delivery-wait", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWaitCases.corpus path true
  | ["--check-delivery-wait", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWaitCases.corpus path false
  | ["--output-archive", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ArchiveCases.corpus path true
  | ["--check-archive", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ArchiveCases.corpus path false
  | ["--output-receipt", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptCases.corpus path true
  | ["--check-receipt", path] =>
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptCases.corpus path false
  | ["--output-cleanup", path] => HoiminOracle.ReportCleanup.Cases.corpus path true
  | ["--check-cleanup", path] => HoiminOracle.ReportCleanup.Cases.corpus path false
  | ["--sensitivity"] =>
    let status ← ITF.sensitivity
    if status != 0 then return status
    let resumed ← HoiminOracle.WorkerSettlement.Resume.ITF.sensitivity
    if resumed != 0 then return resumed
    let failures ← HoiminOracle.WorkerSettlement.Failure.ITF.sensitivity
    if failures != 0 then return failures
    let scheduler ← HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Cases.sensitivity
    if scheduler != 0 then return scheduler
    let finalWrite ← HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWriteCases.sensitivity
    if finalWrite != 0 then return finalWrite
    let delivery ← HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.DeliveryWaitCases.sensitivity
    if delivery != 0 then return delivery
    let archive ← HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ArchiveCases.sensitivity
    if archive != 0 then return archive
    let receipt ← HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptCases.sensitivity
    if receipt != 0 then return receipt
    HoiminOracle.ReportCleanup.Cases.sensitivity
  | ["--check-report-graphs", dir] => HoiminOracle.ReportExport.TLC.check dir
  | ["--check-quint", dir] =>
    HoiminOracle.ReportExport.Audit.check
    let status ← ITF.check dir
    if status != 0 then return status
    let resumed ← HoiminOracle.WorkerSettlement.Resume.ITF.check dir
    if resumed != 0 then return resumed
    let failures ← HoiminOracle.WorkerSettlement.Failure.ITF.check dir
    if failures != 0 then return failures
    HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptITF.check dir
  | _ =>
    IO.eprintln "usage: generate_worker_settlement --output PATH | --check PATH | --sensitivity | --check-quint DIR | --check-report-graphs DIR | --output-stream PATH | --check-stream PATH | --output-resume PATH | --check-resume PATH | --output-scheduler PATH | --check-scheduler PATH | --output-final-write PATH | --check-final-write PATH | --output-delivery-wait PATH | --check-delivery-wait PATH | --output-archive PATH | --check-archive PATH | --output-receipt PATH | --check-receipt PATH | --output-cleanup PATH | --check-cleanup PATH"
    return 2

end HoiminOracle.Cli.WorkerSettlementAuditMain

def main := HoiminOracle.Cli.WorkerSettlementAuditMain.main
