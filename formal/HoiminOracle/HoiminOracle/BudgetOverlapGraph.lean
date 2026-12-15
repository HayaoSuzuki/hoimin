import HoiminOracle.BudgetCompletion
import HoiminOracle.VerifyBudgetITF

namespace HoiminOracle.TopBudgetProjection.Gate.Overlap.Graph
open Lean (Json toJson)
open HoiminOracle.Completion (Command Journal Ledger Result run)
open Completions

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

-- Normalize the baseline output ID to one. Before the first budget
-- observation the reset has completed out of order and created one gap.
private structure Accounts where
  ledger : Ledger
  journal : Journal

private def applyCommands (a : Accounts) (ops : List (Command × Result)) (dest : State) :
    Except String Accounts := do
  let cmds := ops.map Prod.fst
  let (l, actual) := run Ledger.step a.ledger cmds
  let (j, expected) := run Journal.step a.journal cmds
  unless actual == expected && expected == ops.map Prod.snd && tracks 1 dest j do
    throw s!"completion mismatch for {repr cmds} reaching {repr dest}"
  return ⟨l, j⟩

private def request (s : State) (a : Accounts) : Nat :=
  match s.gate with
  | .observing => 3
  | .warning _ => 4
  | _ => a.ledger.next

private def advance (s : State) (a : Accounts) (e : Event) (dest : State) (reply : Reply) :
    Except String Accounts := do
  let ops : List (Command × Result) ← match callback 1 e with
    | some (id, completion) =>
      let op := (Command.complete id completion, replyResult reply)
      match e, dest.gate, reply with
      | .budget (.observe _), .warning _, .accepted => pure [op, (.issue .output, .issued)]
      | _, _, _ => pure [op]
    | none =>
      let retire := (Command.retire, Result.retiredAll)
      match e with
      | .budget (.stop .baselineFailure) => pure [(.complete 1 .failure, .ok), retire]
      | .budget (.stop .failure) => pure [(.complete (request s a) .failure, .ok), retire]
      | .budget (.stop .cancel) | .budget (.stop .deadline) => pure [retire]
      | _ => throw "unhandled completion input"
  applyCommands a ops dest

private def entries (a : Accounts) : Nat :=
  ((List.range a.ledger.next).filter a.ledger.cursor.gaps).length

-- Discover states in breadth-first order. Every edge stores the expected
-- result and destination, including self-loops on rejected callbacks.
private def graph : Except String (String × Nat × Nat) := do
  let mut states : Array State := #[⟨.observing, false⟩]
  let start ← applyCommands ⟨.start, .start⟩ [
    (.issue .output, .issued), (.issue .reset, .issued),
    (.complete 2 (.success .reset), .ok), (.issue .budget, .issued)] ⟨.observing, false⟩
  let mut accounts := #[start]
  let mut rows := #[]
  let mut count := 0
  for index in [:64] do
    let some s := states[index]? | break
    let some a := accounts[index]? | throw "missing completion history"
    let mut edges := #[]
    for e in commands do
      let some (next, reply) := step ITF.fixture s e | continue
      let target := states.idxOf next
      let after ← advance s a e next reply
      if target == states.size then
        states := states.push next
        accounts := accounts.push after
      else
        let some known := accounts[target]? | throw "missing destination history"
        unless entries known == entries after && request next known == request next after do
          throw s!"inconsistent completion histories at {target}"
      edges := edges.push (Json.mkObj [("dispatch", dispatch e),
        ("result", ITF.result reply), ("target", toJson target)])
    count := count + edges.size
    let row := Json.mkObj ([("output", .str (slot s)), ("edges", .arr edges),
      ("rank", toJson s.rank), ("entries", toJson (entries a)),
      ("requestOffset", toJson (request s a - 1))] ++ ITF.fields s.gate)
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
