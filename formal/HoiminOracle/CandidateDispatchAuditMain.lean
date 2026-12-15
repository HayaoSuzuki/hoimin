import HoiminOracle.CandidateDispatchITF
import HoiminOracle.CandidateDispatchDrainITF

namespace HoiminOracle.CandidateDispatch.Audit
open Lean (Json toJson)

-- Ranks 1, 2, 3 map to m1, m10, m2 in Rust. Include both orders,
-- repeated requests, an empty filter and an unrequested candidate.
private def plans : List Plan :=
  [Mode.explicitIds, .ordered].flatMap fun mode =>
    [[], [2], [3,1], [1,3], [3,1,3], [3,2,1], [2,3,1,2]].map (Plan.mk mode)

private def events : List Event :=
  [.supply 1, .supply 2, .supply 3, .eof, .wrongWorker, .complete,
   .body none, .body (some 1), .body (some 2), .body (some 3)]

private def tag (kind : String) (id : Option Nat := none) : Json :=
  Json.mkObj (("kind", .str kind) :: id.toList.map (fun n => ("id", toJson n)))

private def event : Event → Json
  | .supply n => tag "supply" n
  | .eof => tag "eof"
  | .wrongWorker => tag "wrongWorker"
  | .complete => tag "complete"
  | .body id => tag "body" id

private def result : Result → Json
  | .accepted => tag "accepted"
  | .missing n => tag "missing" n
  | .wrongWorker => tag "wrongWorker"
  | .mismatch expected _ => tag "mismatch" expected

private def phase : Phase → Json
  | .scanning => tag "scanning"
  | .applying id => tag "applying" id
  | .fetching id _ => tag "fetching" id
  | .finished => tag "finished"

private def graph (p : Plan) : Except String (Json × Nat × Nat) := do
  let mut states : Array State := #[{}]
  let mut rows := #[]
  let mut count := 0
  -- Three IDs give 16 possible ordered lists without repetitions.
  -- Each list can have a scan, an apply, at most three fetches and a finish.
  for index in [:16 * 6] do
    let some s := states[index]? | break
    let mut edges := #[]
    for e in events do
      let some c := step p s e | continue
      let target := states.idxOf c.state
      if target == states.size then states := states.push c.state
      edges := edges.push (Json.mkObj [("event", event e), ("result", result c.result),
        ("dispatch", toJson c.dispatch), ("target", toJson target)])
    count := count + edges.size
    rows := rows.push (Json.mkObj [("phase", phase s.phase), ("edges", .arr edges)])
  unless rows.size == states.size do throw "incomplete candidate dispatch graph"
  let doc := Json.mkObj [("ordered", toJson (p.mode == .ordered)),
    ("requested", toJson p.requested), ("priority", toJson p.priority), ("nodes", .arr rows)]
  return (doc, states.size, count)

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  let mut states := 0
  let mut edges := 0
  for p in plans do
    let (doc, n, m) ← IO.ofExcept (graph p)
    output := output ++ doc.compress ++ "\n"
    states := states + n
    edges := edges + m
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale candidate dispatch corpus: {path}"
    return 1
  IO.println s!"{plans.length} candidate plans, {states} states, {edges} transitions"
  return 0

end HoiminOracle.CandidateDispatch.Audit

open HoiminOracle.CandidateDispatch

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => Audit.corpus path true
  | ["--check", path] => Audit.corpus path false
  | ["--sensitivity"] => ITF.sensitivity
  | ["--check-quint", dir] => do
    let status ← ITF.check dir
    if status != 0 then return status
    Drain.ITF.check dir
  | _ =>
    IO.eprintln "usage: generate_candidate_dispatch --output PATH | --check PATH | --sensitivity | --check-quint DIR"
    return 2
