import HoiminOracle.BudgetOverlap
import HoiminOracle.VerifyBudgetITF

namespace HoiminOracle.TopBudgetProjection.Gate.Overlap.Graph
open Lean (Json toJson)

private def commands : List Event :=
  [.output, .budget (.stop .baselineFailure)] ++ ITF.commands.map Event.budget

private def dispatch : Event → Json
  | .output => BudgetTrace.tag "Output"
  | .budget e => ITF.dispatch e

private def slot (s : State) : String :=
  match s.outputReply with
  | .accepted => "Pending"
  | .late => "Retired"
  | .duplicate => "Completed"

-- Discover states in breadth-first order. Every edge stores the expected
-- result and destination, including self-loops on rejected callbacks.
private def graph : Except String (String × Nat × Nat) := do
  let mut states : Array State := #[⟨.observing, false⟩]
  let mut rows := #[]
  let mut count := 0
  for index in [:64] do
    let some s := states[index]? | break
    let mut edges := #[]
    for e in commands do
      let some (next, reply) := step ITF.fixture s e | continue
      let target := states.idxOf next
      if target == states.size then states := states.push next
      edges := edges.push (Json.mkObj [("dispatch", dispatch e),
        ("result", ITF.result reply), ("target", toJson target)])
    count := count + edges.size
    let row := Json.mkObj ([("output", .str (slot s)), ("edges", .arr edges),
      ("rank", toJson s.rank)] ++ ITF.fields s.gate)
    rows := rows.push (row.compress ++ "\n")
  unless states.size == rows.size do throw "budget overlap graph exceeded traversal bound"
  return (String.join rows.toList, states.size, count)

def audit (path : System.FilePath) (write : Bool) : IO UInt32 := do
  match graph with
  | .error reason =>
    IO.eprintln reason
    return 1
  | .ok (expected, states, edges) =>
    if write then IO.FS.writeFile path expected
    else if (← IO.FS.readFile path) != expected then
      IO.eprintln s!"stale budget overlap graph: {path}"
      return 1
    IO.println s!"budget overlap graph: {states} states, {edges} transitions"
    return 0

end HoiminOracle.TopBudgetProjection.Gate.Overlap.Graph
