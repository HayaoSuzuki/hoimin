import HoiminOracle.ManagedEnvironmentStickyBound
import HoiminOracle.ManagedEnvironmentContentionITF

namespace HoiminOracle.ManagedEnvironment.Contention.Sticky.ITF

open Lean (Json toJson)
open TransitionTrace

private structure Replay where
  m : Monitor 4 := {}
  cut : Fin 4 → String := fun _ => "Unmarked"

-- Evaluate possible with the new failure visible. This uses the actual
-- sampled bits, independently of Quint's threshold on the read count.
private def mark (n : Monitor 4) (i : Fin 4) : String :=
  let j := n.registry.jobs i
  if j.reply == .retired || j.reply == .reusable then "Published"
  else if j.phase != .holding then "Unclaimed"
  else if possible n.counters (n.checks i) then "Eligible"
  else "Missed"

private def nextRow (p : Replay) (x : Input 4) : Option Replay := do
  let n ← Sample.step Contention.ITF.worker p.m x
  let first := !(p.m.counters.reapFailed || p.m.counters.joinFailed) &&
    (n.counters.reapFailed || n.counters.joinFailed)
  return ⟨n, if first then mark n else p.cut⟩

private def reads (z : Check) : Json :=
  let (reap, output) := match z with
    | .pending => (false, false)
    | .first bad => (bad, false)
    | .both r => (r.reapFailed, r.joinFailed)
  Json.mkObj [("count", number (2 - Sample.unread z)),
    ("reap", toJson reap), ("output", toJson output)]

private def entries (f : Fin 4 → Json) :=
  Json.mkObj [("#map", toJson ((List.finRange 4).map fun i => [number i.val, f i]))]

private def row (index : Nat) (p : Replay) : Json :=
  let flags := Json.mkObj [
    ("cut", entries fun i => tag (p.cut i)),
    ("checks", entries fun i => reads (p.m.checks i)),
    ("reap", toJson p.m.counters.reapFailed), ("output", toJson p.m.counters.joinFailed)]
  -- The inner registry advances only for request operations.
  let count := 6 * 4 + 1 - Bound.balance p.m.registry
  (Contention.ITF.rowAt index count p.m.registry).setObjVal! "flags" flags

private def choices : List (Input 4) :=
  [.supervisor (.reap false), .supervisor (.join false)] ++
  Contention.ITF.commands.map Input.request ++
  (List.finRange 4).flatMap fun i => [.reap i, .output i]

private def trace : EnvironmentTrace Replay (Input 4) :=
  { start := {}, commands := choices, advance := nextRow, row }

private def start (i : Fin 4) : List (Input 4) :=
  [.request (.act i .submit), .request (.act i .poll), .request (.act i .claim)]

private def leave (i : Fin 4) : List (Input 4) := [.request (.act i .release), .request (.act i .leave)]

private def finish (i : Fin 4) (ok : Bool) : List (Input 4) :=
  [.reap i, .output i, .request (.act i (.publish ok))] ++ leave i

private def refused := start 2 ++ leave 2 ++ [.request .close]

private def between := start 0 ++ start 3 ++
  [.reap 0, .reap 3, .supervisor (.reap false), .output 0, .request (.act 0 (.publish true)),
   .request (.act 0 .release), .output 3, .request (.act 3 (.publish true))] ++ leave 3 ++
  start 1 ++ [.request (.act 0 .leave)] ++ finish 1 false ++ refused

private def splitRead := start 0 ++ start 3 ++
  [.reap 0, .output 0, .reap 3, .supervisor (.join false), .output 3,
   .request (.act 3 (.publish false))] ++ leave 3 ++
  [.request (.act 0 (.publish true))] ++ leave 0 ++ start 1 ++ finish 1 false ++ refused

private def early := [.supervisor (.reap false)] ++ start 0 ++ start 3 ++
  finish 0 false ++ finish 3 false ++ start 1 ++ leave 1 ++ refused

private def unread := start 0 ++ [.reap 0, .output 0, .request (.act 0 (.publish true)),
  .request (.act 0 .release), .supervisor (.join false)] ++ start 1 ++ start 3 ++
  [.request (.act 0 .leave)] ++ finish 3 false ++ finish 1 false ++ refused

private def overlap := start 0 ++ finish 0 true ++ start 1 ++ start 3 ++
  [.supervisor (.reap false), .supervisor (.join false)] ++ finish 1 false ++ finish 3 false ++ refused

private def longest := start 0 ++ finish 0 true ++ start 1 ++ finish 1 true ++ start 2 ++ start 3 ++
  [.supervisor (.join false), .supervisor (.reap false)] ++ finish 2 false ++ finish 3 false ++
  [.request .close]

-- Each corruption changes a single complete ITF row.
def sensitivity : Bool :=
  (trace.detects between 1 fun _ x q =>
    if x == .output 0 then some { q with m := write q.m 0 (.both ⟨true, false⟩) }
    else none) &&
  (trace.detects splitRead 1 fun _ x q =>
    if x == .output 3 then some { q with m := write q.m 3 (.both ⟨false, false⟩) }
    else none) &&
  (trace.detects early 1 fun _ x q =>
    if x == .request (.act 0 .claim) then some { q with cut := fun _ => "Published" }
    else none) &&
  (trace.detects unread 1 fun _ x q =>
    if x == .supervisor (.join false) then some { q with cut := fun _ => "Unclaimed" }
    else none) &&
  (trace.detects overlap 1 fun _ x q =>
    if x == .supervisor (.join false) then
      some { q with m := { q.m with counters := { q.m.counters with reapFailed := false } } }
    else none) &&
  trace.detects longest 1 fun _ x q =>
    if x == .request .close then some { q with m := write q.m 2 .pending } else none

def check (dir : System.FilePath) : IO UInt32 :=
  let limit := 8 * 4 + 3
  trace.check dir "environment_sticky" [
    ("betweenStep_0", between), ("splitStep_0", splitRead), ("beforeStep_0", early),
    ("unreadStep_0", unread), ("overlapStep_0", overlap), ("longestStep_0", longest)]
    limit ["s", "flags"] limit

end HoiminOracle.ManagedEnvironment.Contention.Sticky.ITF
