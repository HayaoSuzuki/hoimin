import HoiminOracle.ManagedEnvironmentInterruption
import HoiminOracle.ManagedEnvironmentSerialization
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.Contention.ITF

open Lean (Json toJson)
open TransitionTrace

def worker (i : Fin 4) : Nat := if i = 3 then 1 else 0
def commands : List (Command 4) :=
  .close :: (List.finRange 4).flatMap fun i =>
    [.submit, .poll, .leave, .claim, .publish true, .publish false, .release].map (Command.act i)

private def phase : Phase → String
  | .free => "Free" | .submitted => "Submitted" | .queued => "Queued"
  | .holding => "Holding" | .returning => "Returning"
  | .finished => "Finished" | .discarded => "Discarded"

private def reply : Reply → String
  | .pending => "Pending" | .unavailable => "Unavailable"
  | .reusable => "Reusable" | .retired => "Retired" | .unstarted => "Unstarted"

private def slot : Slot → String
  | .unused => "Unused" | .creating => "Creating" | .resetting => "Resetting"
  | .dirty => "Dirty" | .retired => "Quarantined" | _ => "Invalid"

private def job (j : Job) : Json :=
  Json.mkObj [("phase", tag (phase j.phase)), ("waiting", toJson j.waiting),
    ("reply", tag (reply j.reply))]

def rowAt (index localStep : Nat) (p : State 4) : Json :=
  let jobs := (List.finRange 4).map fun i => [number i.val, job (p.jobs i)]
  let slots := [0, 1].map fun w => [number w, tag (slot (p.slots w))]
  let fields := Json.mkObj [
    ("jobs", Json.mkObj [("#map", toJson jobs)]), ("slot", Json.mkObj [("#map", toJson slots)]),
    ("sealed", toJson p.sealed), ("active", number (frame p).counts.tasks), ("index", number localStep)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def row (index : Nat) := rowAt index index

private def trace : EnvironmentTrace (State 4) (Command 4) :=
  { start := {}, commands, advance := next worker, row }

private def start (i : Fin 4) : List (Command 4) :=
  [.act i .submit, .act i .poll, .act i .claim]

private def finish (i : Fin 4) (ok : Bool) : List (Command 4) :=
  [.act i (.publish ok), .act i .release]

private def reverseOrder : List (Command 4) :=
  [.act 0 .submit] ++ start 1 ++ [.act 1 .leave] ++ start 3 ++
  [.act 0 .poll, .act 0 .claim, .act 0 .release, .act 0 .leave] ++ finish 1 true ++
  start 2 ++ [.close] ++ finish 3 false ++ [.act 3 .leave] ++ finish 2 true ++ [.act 2 .leave]

private def unread : List (Command 4) :=
  start 0 ++ finish 0 true ++ start 1 ++ [.act 0 .leave] ++ start 2 ++
  [.act 2 .release, .act 2 .leave, .act 3 .submit, .close, .act 3 .leave] ++
  finish 1 false ++ [.act 1 .leave]

private def retired : List (Command 4) :=
  [.act 0 .submit, .act 0 .poll, .act 0 .leave, .act 0 .claim] ++ finish 0 false ++
  start 1 ++ [.act 1 .release, .act 1 .leave, .act 2 .submit, .act 2 .leave,
    .act 3 .submit, .close, .act 3 .poll, .act 3 .claim, .act 3 .release, .act 3 .leave]

private def gapOrder : List (Command 4) :=
  start 0 ++ [.act 0 (.publish true)] ++ start 1 ++
  [.act 0 .release, .act 0 .leave, .act 2 .submit, .act 2 .poll, .act 2 .leave,
    .act 1 (.publish true), .act 2 .claim, .act 1 .release, .act 1 .leave] ++ start 3 ++
  [.act 2 (.publish false), .close, .act 3 (.publish true), .act 2 .release,
    .act 3 .release, .act 3 .leave]

private def stale (q : State 4) (w : Nat) (s : Slot) : State 4 :=
  { q with slots := fun i => if i = w then s else q.slots i }

-- Corrupt one row at a time. Preserve the original schedule length so
-- rejection must come from a state disagreement, not a truncated file.
private def normalSensitivity : Bool :=
  (trace.detects reverseOrder 1 fun p c q =>
    if c = .act 1 .leave then some (replace q 1 0 { (p.jobs 1) with
      phase := .discarded, waiting := false } .unused) else none) &&
  (trace.detects unread 1 fun _ c q =>
    if c = .act 0 .leave then some (stale q 0 .dirty) else none) &&
  (trace.detects retired 2 fun _ c q =>
    match c with
    | .act i .claim =>
      if (q.jobs i).reply = .unavailable then
        some (replace q i (worker i) ⟨.holding, true, .pending⟩ .creating)
      else none
    | _ => none) &&
  trace.detects gapOrder 2 fun _ c q =>
    match c with
    | .act i .release =>
      if (q.slots (worker i)) = .resetting then some (stale q (worker i) .dirty) else none
    | _ => none

open Interruption (Input Model)

private def lossRow (index : Nat) (p : Model 4) : Json :=
  let lost := [0, 1].map fun w => [number w, toJson (p.lost w)]
  (row index p.raw).setObjVal! "lost" (Json.mkObj [("#map", toJson lost)])

private def lossTrace : EnvironmentTrace (Model 4) (Input 4) :=
  { start := {}
    commands := commands.map Input.normal ++ (List.finRange 4).flatMap fun i =>
      [.normal (.act i .cancelQueued), .interrupt i]
    advance := Interruption.advance worker
    row := lossRow }

private def losing (before : List (Command 4)) (i : Fin 4) (after : List (Command 4)) :=
  before.map Input.normal ++ [.interrupt i] ++ after.map Input.normal

private def refused (i : Fin 4) := start i ++ [.act i .release, .act i .leave]

private def sealWithPeer : List (Command 4) := [.act 3 .submit, .close, .act 3 .leave]

private def unstartedCall (i : Fin 4) : List (Command 4) :=
  [.act i .submit, .act i .poll, .act i .cancelQueued, .act i .leave]

private def emptyQueue :=
  let plan : List (Command 4) := unstartedCall 0 ++
    [.act 1 .submit, .act 1 .leave, .act 2 .submit, .act 2 .leave] ++ sealWithPeer
  plan.map Input.normal

private def dirtyQueue :=
  let plan : List (Command 4) := start 0 ++ finish 0 true ++ [.act 0 .leave] ++ unstartedCall 1 ++
    start 2 ++ finish 2 true ++ [.act 2 .leave] ++ sealWithPeer
  plan.map Input.normal

private def lostCreate := losing (start 0) 0
  ([.act 0 .leave] ++ refused 1 ++ [.act 2 .submit, .act 2 .leave] ++ sealWithPeer)

private def lostReset := losing
  (start 0 ++ finish 0 true ++ [.act 0 .leave] ++ start 1 ++ [.act 1 .leave]) 1
  (refused 2 ++ sealWithPeer)

private def lostPeer := losing
  (start 0 ++ start 3 ++ [.act 1 .submit, .act 2 .submit, .close]) 3
  ([.act 3 .leave, .act 2 .leave, .act 1 .poll, .act 1 .claim, .act 1 .release,
    .act 1 .leave] ++ finish 0 true ++ [.act 0 .leave])

-- Do not accept a fabricated write to the raw slot, a missed task
-- cancellation or a lost flag attached to the surviving peer.
def sensitivity : Bool :=
  normalSensitivity &&
  (lossTrace.detects emptyQueue 1 fun _ c q =>
    if c = .normal (.act 0 .cancelQueued) then some { q with raw := stale q.raw 0 .creating }
    else none) &&
  (lossTrace.detects dirtyQueue 1 fun _ c q =>
    if c = .normal (.act 1 .cancelQueued) then some { q with raw := stale q.raw 0 .retired }
    else none) &&
  (lossTrace.detects lostCreate 1 fun p c q =>
    if c = .interrupt 0 then some { q with lost := p.lost } else none) &&
  (lossTrace.detects lostReset 1 fun _ c q =>
    if c = .interrupt 1 then some { q with raw := Interruption.view q } else none) &&
  lossTrace.detects lostPeer 1 fun _ c q =>
    if c = .interrupt 3 then some { q with lost := fun w => w == 0 } else none

def check (dir : System.FilePath) : IO UInt32 := do
  -- Bound.tight includes the one-time seal, even with all four
  -- tickets targeting the same worker. Reject short active prefixes.
  let limit := 6 * 4 + 1
  let normal ← trace.check dir "environment_contention" [
    ("reverseStep_0", reverseOrder), ("unreadStep_0", unread),
    ("retiredStep_0", retired), ("gapStep_0", gapOrder)] limit (sampleLimit := limit)
  if normal != 0 then return normal
  lossTrace.check dir "environment_interruption" [
    ("emptyQueueStep_0", emptyQueue), ("dirtyQueueStep_0", dirtyQueue),
    ("lostCreateStep_0", lostCreate), ("lostResetStep_0", lostReset),
    ("lostPeerStep_0", lostPeer)] 19 ["s", "lost"] limit

end HoiminOracle.ManagedEnvironment.Contention.ITF
