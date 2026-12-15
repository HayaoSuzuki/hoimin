import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceipt
import HoiminOracle.TransitionTrace

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptITF
open Lean (Json toJson)
open TransitionTrace (number tag)
open Receipt (Trial publicationExit)

private def field (j : Json) (k : String) := j.getObjVal? k
private def nat (j : Json) : Except String Nat := do
  let some n := (← (← field j "#bigint").getStr?).toNat? | throw "expected natural"
  unless j == number n do throw "non-canonical ITF integer"
  return n

private def result (j : Json) : Except String (Option Receipt.Result) := do
  if j == tag "Pending" then return none
  if j == tag "Saved" then return some .saved
  for name in ["DestinationOccupied", "CapacityFailed", "WriteFailed", "CloseFailed",
      "SyncFailed", "ReadbackFailed", "PublishFailed", "LiveOutputFailed", "Deadline", "Interrupted"] do
    if j == tag "Failed" (tag name) then
      return some (if name == "Interrupted" then .interrupted
        else if name == "Deadline" then .timeout else .refused)
  throw "unknown publication result"

-- Project the fields shared with the CLI model. Neither report protocol
-- includes SQLite, nor do its snapshots carry a dispatch command.
private def validate (p : Json) : Except String Unit := do
  let report ← field p "report"
  let code ← nat (← field report "exit")
  let live ← field p "liveRun"
  if (← field live "tag") == .str "SummarySent" then
    unless live == tag "SummarySent" (number code) do throw "summary exit changed"
  let status ← result (← field p "result")
  let cmd ← field p "command"
  if cmd != tag "AwaitingExit" then
    let some r := status | throw "pending receipt returned"
    unless cmd == tag "Returned" (number (publicationExit code r)) do throw "wrong command exit"
  let dest ← field p "destination"
  let installed := (← field dest "tag") == .str "Published"
  unless installed == (status == some .saved) do throw "publication receipt disagrees with entry"
  if installed then
    let data ← field report "jsonl"
    unless dest == tag "Published" (Json.mkObj [("#tup", .arr #[number 1, data])]) &&
        (← field p "readback") == Json.mkObj [("file", number 1), ("decoded", data),
          ("readerAccepted", toJson true)] &&
        (← field p "synced") == toJson true && (← field report "finalEvent") == toJson true do
      throw "unvalidated archive"

private def lateReceipt (rows : Array Json) : Except String Unit := do
  let t : Trial := ⟨.install, false, true, false, false, true⟩
  let some code := t.exitCode | throw "missing archive exit"
  unless rows.size == 13 do throw "unexpected late receipt schedule"
  for i in [0:rows.size] do
    let row := rows[i]!
    let p ← field row "ReportExportModel::P::s"
    let h ← field row "ReportExport::ReportExportModel::handoff"
    let b ← field row "ReportExportModel::B::s"
    let wait := if i < 11 then tag "Waiting" else tag "InstallationUnconfirmed" (number code)
    unless (← field h "wait") == wait && (← field p "command") == tag "AwaitingExit" do
      throw s!"wrong waiter observation at {i}"
    if i ≥ 10 then
      let done := i == 12 && t.installed
      unless (← field p "liveRun") == tag "SummarySent" (number 4) &&
          (← field h "operation") == tag (if done then "Idle" else "Installing") &&
          (← field p "result") == tag (if done then "Saved" else "Pending") &&
          (← field b "staged") == number (if done then 0 else 1) &&
          (← field b "published") == number (if done then 1 else 0) do
        throw s!"wrong install handoff at {i}"

private def projection (doc : Json) (exported late : Bool) : Except String Nat := do
  let .arr rows ← field doc "states" | throw "missing ITF states"
  let key := if exported then "ReportExportModel::P::s" else "ReportPublication::ReportPublicationModel::s"
  let vars := if exported then [key, "ReportExportModel::B::s", "ReportExport::ReportExportModel::handoff"]
              else [key]
  unless (← field doc "vars") == toJson vars && rows.size ≥ 2 do throw "invalid report trace"
  for (row, i) in rows.zipIdx do
    unless (← field row "#meta") == Json.mkObj [("index", toJson i)] do throw "wrong ITF index"
    validate (← field row key)
  if late then lateReceipt rows
  return rows.size

private def reject (doc : Json) (exported : Bool) (index : Nat)
    (key name : String) (replacement : Json) : Except String Unit := do
  let .arr rows ← field doc "states" | throw "missing ITF states"
  let some row := rows[index]? | throw "missing witness row"
  let p ← field row key
  unless (← field p name) != replacement do throw s!"unchanged witness {name}"
  let changed := row.setObjVal! key (p.setObjVal! name replacement)
  let corrupted := doc.setObjVal! "states" (.arr (rows.set! index changed))
  if (projection corrupted exported exported).isOk then throw s!"accepted mutation of {name}"

def check (dir : System.FilePath) : IO UInt32 := do
  let mut count := 0
  let mut observations := 0
  for exported in [false, true] do
    let stem := if exported then "report_export" else "report_publication"
    let fixed := if exported then ["lateReceiptStep", "footerRefusalStep", "stoppedReadBackStep"]
      else ["lateCollisionStep", "saveFailureWhileRunningStep", "savedIncompleteStep", "unreadableArchiveStep"]
    let files := ["0", "1", "2", "3"] ++ fixed.map (· ++ "_0")
    for file in files do
      let path := dir / s!"{stem}_{file}.itf.json"
      let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile path))
      match projection doc exported (file == "lateReceiptStep_0") with
      | .error msg => throw (IO.userError s!"{path}: {msg}")
      | .ok n =>
        if file == "savedIncompleteStep_0" then
          let key := "ReportPublication::ReportPublicationModel::s"
          IO.ofExcept (reject doc false 7 key "command" (tag "Returned" (number 0)))
          IO.ofExcept (reject doc false 6 key "synced" (toJson false))
          IO.ofExcept (reject doc false 5 key "liveRun" (tag "SummarySent" (number 2)))
        if file == "lateReceiptStep_0" then
          IO.ofExcept (reject doc true 11 "ReportExportModel::B::s" "staged" (number 0))
          IO.ofExcept (reject doc true 12 "ReportExport::ReportExportModel::handoff" "wait"
            (tag "Waiting"))
        observations := observations + n
        count := count + 1
  IO.println s!"checked {count} report histories, {observations} publication snapshots"
  return 0

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.ReceiptITF
