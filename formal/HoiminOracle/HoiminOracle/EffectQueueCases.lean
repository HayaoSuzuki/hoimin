import HoiminOracle.EffectQueueReplay

namespace HoiminOracle.EffectQueue

inductive Stop where
  | cancel | deadline | disk
  deriving DecidableEq, BEq, Repr

def Stop.name : Stop → String
  | .cancel => "cancel"
  | .deadline => "deadline"
  | .disk => "disk"

private def stops : List Stop := [.cancel, .deadline, .disk]

private def schedules : Nat → List (List Stop)
  | 0 => [[]]
  | n + 1 => (schedules n).flatMap fun xs => stops.map (· :: xs)

private def output : Op := .issue .emitOutput .output
private def ack : Op := .complete (.success .output) true
private def cleanup : Op := .issue .cleanup (.cleanup [])
private def preserve : List Op := [.retry, .sweep, .observe]

-- Before run_started, ordinary stops issue a replacement. The first
-- disk stop protects run_started and the diagnostic that follows it.
private def early : Bool → List Stop → List Op
  | _, [] => []
  | disk, stop :: rest =>
    let protectedHead := disk || stop == .disk
    let next := if protectedHead then preserve else [.retry, .retire, .sweep, output, .observe]
    next ++ early protectedHead rest

def plan (prefixStops : List Stop) (defer : Bool) : List Op :=
  -- The unresolved target request only needs a pending ledger slot.
  -- No target reply is consumed in this fixture.
  let initial : List Op := [.issue .resolveTargets .budget, .observe]
  -- Only the first stop sees ResolveTargets. A later disk stop already
  -- sees the protected run_started request, even after cancellation.
  let bootstrap := match prefixStops with
    | [] => []
    | first :: rest =>
      [.retry, .retire, .sweep, output, .observe] ++ early (first == .disk) rest
  let diagnostic := if prefixStops.contains .disk then
      [ack, .retire, output, .observe] ++ preserve
    else []
  let finish := if defer then
      -- Deferred cleanup stays queued until the failure removes its ID.
      [.retry, .complete .failure false, .retire, .sweep, output, .observe, ack]
    else [.complete (.success (.cleanup [])) true]
  initial ++ bootstrap ++ diagnostic ++ [ack, cleanup, .observe] ++
    preserve ++ finish ++ [output, .observe] ++ preserve ++ [ack, .observe]

structure Case where
  earlyStops : List Stop
  lateStop : Stop
  deferred : Bool
  snapshots : List (List Nat)
  retired : List Nat

def casesToRun : List Case := (schedules 3).flatMap fun xs =>
  [false, true].flatMap fun defer =>
    match replay .start [] (plan xs defer) with
    | none => []
    | some result =>
      stops.map fun late => ⟨xs, late, defer, result.snapshots,
        (List.range result.last.next).filter result.last.retired⟩

def audit : Bool :=
  casesToRun.length == 162 && casesToRun.all fun c =>
    let firstDisk := c.earlyStops.takeWhile (· != .disk)
    let replaced := max 1 firstDisk.length
    c.retired == List.range' 1 replaced && c.snapshots.getLast? == some [] &&
    c.snapshots.dropLast.all (fun q => q.length == 1) &&
    c.snapshots.length == 9 + (if c.earlyStops.contains .disk then 2 else 0) +
      c.deferred.toNat

def sensitive : Bool :=
  (replay .start [] [.retry]).isNone &&
  (replay .start [] [output, .retire, ack]).isNone &&
  (replay .start [] [cleanup, .complete (.success (.cleanup [1])) true]).isNone &&
  (replay (.seed Completion.limit) [] [output]).isNone

end HoiminOracle.EffectQueue
