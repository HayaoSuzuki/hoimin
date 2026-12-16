import HoiminOracle.ReportExportWire

namespace HoiminOracle.ReportExport.ITF

open Lean (Json toJson)
open TransitionTrace (tag number)

structure Schedule (A : Type) where
  suffix : String
  length : Nat
  required : List A := []

private def sampled {A : Type} (sizes : List Nat) : List (Schedule A) :=
  sizes.zipIdx.map fun (n, i) => ⟨toString i, n, []⟩

private def fixed {A : Type} (name : String) (events : List A) : Schedule A :=
  ⟨name ++ "Step_0", events.length + 1, events⟩

private def publication : List (Schedule ReportPublication.Action) :=
  let prepare (r : ReportPublication.Report) (accepted : Bool) : List ReportPublication.Action :=
    [.start r false, .finishRun, .close true, .sync true, .read ⟨1, r.data, accepted⟩]
  sampled [7, 7, 7, 6] ++
    [fixed "lateCollision" (prepare ReportPublication.complete true ++
      [.compete, .publish 1 true, .discard, .finishCommand]),
     fixed "saveFailureWhileRunning" [.start ReportPublication.complete false, .failWrite true,
      .test, .finishRun, .discard, .finishCommand],
     fixed "savedIncomplete" (prepare ReportPublication.incomplete true ++
      [.publish 1 true, .finishCommand]),
     fixed "unreadableArchive" (prepare ReportPublication.complete false ++
      [.discard, .finishCommand])]

private def staging : List (Schedule ReportStaging.Action) :=
  sampled [4, 4, 3, 3] ++
    [fixed "cancelledWrite" [.reserve 2 {}, .cancel, .settle 1 false, .cleanup],
     fixed "destinationRefusal" [.reserve 1 ReportStaging.low]]

private def exporting : List (Schedule Action) :=
  let read : List Action := [.start true, .finishRun, .reserve false, .settle true, .close,
    .beginSync, .finishSync true, .beginRead]
  sampled [10, 10, 10, 10] ++
    [fixed "footerRefusal" [.start false, .finishRun, .reserve true, .observeFailure],
     fixed "lateReceipt" (read ++ [.finishRead true, .beginInstall, .stopWaiting false,
      .finishInstall true false]),
     fixed "removalCutoff" (read ++ [.finishRead true, .beginInstall, .finishInstall true false,
      .stopDuringRemoval false]),
     fixed "aliasCutoff" (read ++ [.finishRead true, .beginInstall, .finishInstall true true,
      .stopDuringCleanup false, .settleAlias false]),
     fixed "collisionCutoff" (read ++ [.finishRead true, .beginInstall, .compete,
      .finishInstall true true, .cancel, .stopDuringCleanup true, .discard]),
     fixed "stoppedReadBack" (read ++ [.stop true, .finishCommand, .finishRead true])]

-- There is no dispatch field. A successor must have a witness from
-- the protocol's own actions. Carry the computed state to the next row.
def replay {S A : Type} [BEq A] (p : Audit.Protocol S A) (encode : S → Wire.Snapshot)
    (rows : Array Json) (required : List A := []) : Except String (Array S) := do
  unless rows[0]? == some (Wire.row 0 (encode p.start)) do throw "wrong initial state"
  let mut history := #[p.start]
  let mut s := p.start
  for row in rows[1:] do
    let i := history.size
    let candidates := (p.actions s).filter fun a => required.isEmpty || required[i-1]? == some a
    let some t := candidates.findSome? (fun a => do
      let t ← p.step s a
      guard (Wire.row i (encode t) == row)
      return t) | throw s!"no transition to row {i}"
    history := history.push t
    s := t
  return history

private def reject {S A : Type} [BEq A] (p : Audit.Protocol S A) (encode : S → Wire.Snapshot)
    (rows : Array Json) (i : Nat) (key name : String) (replacement : Json) : Except String Unit := do
  let some row := rows[i]? | throw "missing witness row"
  let obj ← row.getObjVal? key
  unless (← obj.getObjVal? name) != replacement do throw s!"unchanged witness {name}"
  let changed := row.setObjVal! key (obj.setObjVal! name replacement)
  if (replay p encode (rows.set! i changed)).isOk then throw s!"accepted mutation of {name}"

private def controls {S A : Type} [BEq A] (p : Audit.Protocol S A) (encode : S → Wire.Snapshot)
    (suffix : String) (required : List A) (rows : Array Json) : Except String Unit := do
  -- Replay without named actions or prescribed lengths. Skipping a step
  -- keeps all the remaining snapshots valid in isolation.
  if suffix.endsWith "Step_0" && rows.size ≥ 3 then
    let skipped := #[rows[0]!, rows[2]!.setObjVal! "#meta" (Json.mkObj [("index", toJson 1)])]
    if (replay p encode skipped).isOk then throw "accepted a skipped first transition"
  if p.name == "ReportStagingBudget" && suffix == "1" then
    -- Two one-byte feeds have a valid one-step witness, a single two-byte feed.
    let joined := #[rows[0]!, rows[2]!.setObjVal! "#meta" (Json.mkObj [("index", toJson 1)])]
    let _ ← replay p encode joined
  let mutate := reject p encode rows
  if suffix == "savedIncompleteStep_0" then
    let key := "ReportPublication::ReportPublicationModel::s"
    mutate 7 key "command" (tag "Returned" (number 0))
    mutate 6 key "synced" (toJson false)
    mutate 5 key "liveRun" (tag "SummarySent" (number 2))
    mutate 5 key "ranTest" (toJson true)
  if suffix == "lateCollisionStep_0" then
    mutate 6 "ReportPublication::ReportPublicationModel::s" "protected" (number 0)
  if suffix == "cancelledWriteStep_0" then
    let key := "ReportStagingBudget::ReportStagingBudgetModel::s"
    mutate 3 key "staged" (number 3)
    -- A full two-byte settlement after cancellation is possible in
    -- the general protocol. The named history requires a failed prefix.
    let s ← rows[3]!.getObjVal? key
    let full := rows.set! 3 (rows[3]!.setObjVal! key (s.setObjVal! "staged" (number 2)))
    let _ ← replay p encode full
    if (replay p encode full required).isOk then throw "changed named settlement"
  if suffix == "removalCutoffStep_0" then
    mutate 12 "ReportExportModel::B::s" "staged" (number 1)
    mutate 12 "ReportExport::ReportExportModel::handoff" "alias" (tag "OwnedAlias")
  if suffix == "aliasCutoffStep_0" then
    mutate 12 "ReportExportModel::B::s" "staged" (number 1)
    mutate 12 "ReportExport::ReportExportModel::handoff" "alias" (tag "NoAlias")
  if suffix == "collisionCutoffStep_0" then
    mutate 14 "ReportExportModel::B::s" "staged" (number 0)
    mutate 15 "ReportExport::ReportExportModel::handoff" "wait" (tag "Waiting")
  if suffix == "lateReceiptStep_0" then
    mutate 11 "ReportExportModel::B::s" "staged" (number 0)
    mutate 12 "ReportExport::ReportExportModel::handoff" "wait" (tag "Waiting")
    mutate 8 "ReportExport::ReportExportModel::handoff" "operation" (tag "Installing")
    mutate 4 "ReportExport::ReportExportModel::handoff" "footerWritten" (toJson false)

def checkGroup {S A : Type} [BEq A] (p : Audit.Protocol S A) (encode : S → Wire.Snapshot)
    (schedules : List (Schedule A)) (stem : String) (dir : System.FilePath)
    (extra : String → Array S → Except String Unit) : IO Unit := do
  let filename := fun (s : Schedule A) => stem ++ "_" ++ s.suffix ++ ".itf.json"
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith (stem ++ "_") && name.endsWith ".itf.json" &&
        !(schedules.map filename).contains name then
      throw (IO.userError s!"unregistered report history {name}")
  let mut count := 0
  for spec in schedules do
    let file := dir / filename spec
    let doc ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
    let check : Except String Unit := do
      let .arr rows ← doc.getObjVal? "states" | throw "expected states"
      let vars := (encode p.start).map Prod.fst
      unless doc == Json.mkObj [
          ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
          ("vars", toJson vars), ("states", .arr rows)] do throw "unexpected ITF envelope"
      unless rows.size == spec.length do throw s!"expected {spec.length} states"
      let history ← replay p encode rows spec.required
      extra spec.suffix history
      controls p encode spec.suffix spec.required rows
    if let .error msg := check then throw (IO.userError s!"{file}: {msg}")
    count := count + spec.length - 1
  IO.println s!"{p.name}: replayed {schedules.length} histories, {count} transitions"

def check (dir : System.FilePath) (extra : String → Array State → Except String Unit) : IO Unit := do
  checkGroup Audit.staging Wire.staging staging "report_staging_budget" dir (fun _ _ => pure ())
  checkGroup Audit.publication Wire.publication publication "report_publication" dir (fun _ _ => pure ())
  checkGroup Audit.exporting Wire.exporting exporting "report_export" dir extra

end HoiminOracle.ReportExport.ITF
