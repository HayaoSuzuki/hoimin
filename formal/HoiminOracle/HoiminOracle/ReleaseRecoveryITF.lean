import HoiminOracle.ReleaseRecoveryTrace
import Lean.Data.Json

namespace HoiminOracle.ReleaseArtifactHandoff.RecoveryITF
open Lean (Json toJson)
open RecoveryTrace

private def tag (name : String) (value : Json := Json.mkObj [("#tup", .arr #[])]) : Json :=
  Json.mkObj [("tag", .str name), ("value", value)]

-- Compare the whole normalized row. In particular, the two history fields
-- must agree with the winner and the foreign stage preserved by step.
private def encode (index : Nat) (s : Frame) : Json :=
  let owner := match s.phase.owner with
    | none => tag "Free"
    | some w => tag "Held" (tag (if w == .a then "A" else "B"))
  let phase := match s.phase with
    | .idle => "Idle" | .reclaiming _ => "Reclaiming" | .preparing _ => "Preparing"
    | .cleaning _ => "Cleaning" | .cleanupFailed => "CleanupFailed"
    | .recoveryFailed => "RecoveryFailed" | .destinationExists => "DestinationExists"
    | .published => "Published"
  let stage := match s.stage with
    | .absent => "Absent" | .empty => "Empty" | .marked => "Marked" | .partialCopy => "Partial"
    | .checksumDraft => "ChecksumDraft" | .ready => "Ready" | .foreign => "Unrecognized"
  let output := tag (match s.output with
    | .absent => "Missing" | .contender => "Contender" | .installed => "Installed")
  Json.mkObj [
    ("#meta", Json.mkObj [("index", toJson index)]),
    ("s", Json.mkObj [
      ("owner", owner), ("phase", tag phase), ("stage", tag stage),
      ("draftBusy", toJson s.busy), ("output", output), ("firstOutput", output),
      ("foreign", toJson (s.stage == .foreign))])]

-- ITF records states, so a transition needs at least one witnessing event.
private def replay (rows : Array Json) : Except String (Array Frame) := do
  unless rows[0]? == some (encode 0 {}) do throw "wrong initial state"
  let mut current : Frame := {}
  let mut history := #[current]
  for row in rows[1:] do
    let index := history.size
    let some event := events.find? (fun e => encode index (step current e) == row)
      | throw s!"state {index} is not a successor of {repr current}: {row.compress}"
    current := step current event
    history := history.push current
  return history

private structure Schedule where
  suffix : String
  steps : Nat
  checkpoints : List Frame := []
  finalState : Option Frame := none

private def retry (name : String) (stage : AssemblyRecovery.Stage)
    (output : AssemblyRecovery.Output) : Schedule :=
  { suffix := name, steps := 16
    checkpoints := [{ phase := .cleaning .a, stage, output },
      { phase := .cleanupFailed, stage, output }, { phase := .reclaiming .b, stage, output }]
    finalState := some { phase := .destinationExists, output } }

private def schedules : List Schedule :=
  (List.range 4).map (fun i => { suffix := toString i, steps := 24 }) ++ [
    retry "installedRetryStep_0" .marked .installed,
    retry "collisionRetryStep_0" .ready .contender,
    { suffix := "recoveryFailureStep_0", steps := 16
      checkpoints := [{ phase := .cleanupFailed, stage := .marked, output := .installed },
        { phase := .reclaiming .b, stage := .empty, output := .installed },
        { phase := .recoveryFailed, stage := .empty, output := .installed },
        { phase := .reclaiming .a, stage := .empty, output := .installed }]
      finalState := some { phase := .destinationExists, output := .installed } },
    { suffix := "refusesContenderStep_0", steps := 16
      checkpoints := [{ phase := .cleaning .a, stage := .ready, output := .contender },
        { phase := .cleaning .a, output := .contender }]
      finalState := some { phase := .destinationExists, output := .contender } },
    { suffix := "successfulPublicationStep_0", steps := 16
      checkpoints := [{ phase := .cleaning .a, stage := .marked, output := .installed }]
      finalState := some { phase := .published, output := .installed } },
    { suffix := "busyRetryStep_0", steps := 16
      checkpoints := [{ phase := .preparing .a, stage := .checksumDraft },
        { phase := .reclaiming .b, stage := .checksumDraft, busy := true },
        { phase := .reclaiming .b, stage := .checksumDraft }]
      finalState := some { phase := .preparing .b, stage := .empty } }]

private def checkSchedule (schedule : Schedule) (source : String) : Except String Unit := do
  let doc ← Json.parse source
  let .arr rows ← doc.getObjVal? "states" | throw "expected an array of states"
  unless doc == Json.mkObj [
      ("#meta", Json.mkObj [("format", .str "ITF"), ("status", .str "ok")]),
      ("vars", .arr #[.str "s"]), ("states", .arr rows)] do
    throw "unexpected ITF envelope"
  unless rows.size == schedule.steps + 1 do
    throw s!"expected {schedule.steps + 1} states, got {rows.size}"
  let history ← replay rows
  let mut required := schedule.checkpoints
  for s in history do
    if required.head? == some s then required := required.drop 1
  if let some missing := required.head? then throw s!"missing checkpoint {repr missing}"
  if let some last := schedule.finalState then
    unless history.back? == some last do throw s!"expected final state {repr last}"

private def fileName (schedule : Schedule) : String :=
  s!"release_assembly_recovery_{schedule.suffix}.itf.json"

def check (dir : System.FilePath) : IO UInt32 := do
  for entry in ← dir.readDir do
    let name := entry.fileName
    if name.startsWith "release_assembly_recovery_" && name.endsWith ".itf.json" &&
        !(schedules.map fileName).contains name then
      IO.eprintln s!"unregistered release recovery trace: {name}"
      return 1
  let mut count := 0
  for schedule in schedules do
    let path := dir / fileName schedule
    if let .error reason := checkSchedule schedule (← IO.FS.readFile path) then
      IO.eprintln s!"{path}: {reason}"
      return 1
    count := count + schedule.steps
  IO.println s!"checked {schedules.length} release recovery traces, {count} transitions"
  return 0

-- Every alternative below is a reachable state in isolation. Only the edge
-- from its predecessor distinguishes it from a valid recovery.
def sensitivity : IO UInt32 := do
  let rows := #[
    encode 0 {},
    encode 1 { phase := .reclaiming .a },
    encode 2 { phase := .preparing .a, stage := .empty },
    encode 3 { stage := .empty },
    encode 4 { stage := .empty, output := .contender },
    encode 5 { phase := .reclaiming .b, stage := .empty, output := .contender },
    encode 6 { phase := .reclaiming .b, output := .contender },
    encode 7 { phase := .destinationExists, output := .contender }]
  if let .error reason := replay rows then
    IO.eprintln s!"invalid recovery control: {reason}"
    return 2
  let variants : List (String × Nat × Frame) := [
    ("switches_lease_holder", 2, { phase := .preparing .b, stage := .empty }),
    ("skips_stage_removal", 6, { phase := .destinationExists, output := .contender }),
    ("changes_winner_on_retry", 7, { phase := .destinationExists, output := .installed })]
  for (name, index, alternative) in variants do
    if (replay ((rows.extract 0 index).push (encode index alternative))).isOk then
      IO.eprintln s!"accepted illegal recovery transition: {name}"
      return 2
    IO.println s!"{name}: state {index}"
  return 0

end HoiminOracle.ReleaseArtifactHandoff.RecoveryITF
