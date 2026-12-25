import HoiminOracle.ManagedEnvironmentSealed
import HoiminOracle.ManagedEnvironmentSerialization
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.ManagedEnvironment.Contention.ITF

open Lean (Json toJson)
open TransitionTrace

private def worker (i : Fin 4) : Nat := if i = 3 then 1 else 0
private def commands : List (Command 4) :=
  .close :: (List.finRange 4).flatMap fun i =>
    [.submit, .poll, .leave, .claim, .publish true, .publish false, .release].map (Command.act i)

private def phase : Phase → String
  | .free => "Free" | .submitted => "Submitted" | .queued => "Queued"
  | .holding => "Holding" | .returning => "Returning"
  | .finished => "Finished" | .discarded => "Discarded"

private def reply : Reply → String
  | .pending => "Pending" | .unavailable => "Unavailable"
  | .reusable => "Reusable" | .retired => "Retired"

private def slot : Slot → String
  | .unused => "Unused" | .creating => "Creating" | .resetting => "Resetting"
  | .dirty => "Dirty" | .retired => "Quarantined" | _ => "Invalid"

private def job (j : Job) : Json :=
  Json.mkObj [("phase", tag (phase j.phase)), ("waiting", toJson j.waiting),
    ("reply", tag (reply j.reply))]

private def row (index : Nat) (p : State 4) : Json :=
  let jobs := (List.finRange 4).map fun i => [number i.val, job (p.jobs i)]
  let slots := [0, 1].map fun w => [number w, tag (slot (p.slots w))]
  let fields := Json.mkObj [
    ("jobs", Json.mkObj [("#map", toJson jobs)]), ("slot", Json.mkObj [("#map", toJson slots)]),
    ("sealed", toJson p.sealed), ("active", number (frame p).counts.tasks), ("index", number index)]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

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
def sensitivity : Bool :=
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

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_contention" [
    ("reverseStep_0", reverseOrder), ("unreadStep_0", unread),
    ("retiredStep_0", retired), ("gapStep_0", gapOrder)] 25

end HoiminOracle.ManagedEnvironment.Contention.ITF
