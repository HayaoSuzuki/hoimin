import HoiminOracle.WorkerSettlementITF
import HoiminOracle.WorkerSettlementProgress

namespace HoiminOracle.WorkerSettlement.Team.Audit
open Lean (Json toJson)
open ResultLifecycle (Status)

-- The Rust driver exposes pending worker effects while active and only
-- the head output during a stopped drain. Totals come from actual deltas.
private def snapshot (s : State) : Json :=
  let ws := s.workers
  let counted := ws.flatMap (·.log.counts)
  let stages := if s.mode == .active then ws.map Worker.stage else []
  let drain := (pending s).head?.map fun n => (n, if needsStart s then 1 else 4)
  Json.mkObj [("mode", toJson s.mode.code), ("stages", toJson stages), ("drain", toJson drain),
    ("counts", toJson ([Status.killed, .survived, .notRun, .timeout].map counted.count)),
    ("started", toJson (ws.map fun w => w.log.starts != 0)),
    ("finished", toJson (ws.map fun w => !w.log.finishes.isEmpty))]

private def exitCode (s : State) : Nat :=
  match s.cause with
  | some .cancel => 130
  | some .disk => 2
  | some .deadline => 4
  | none => if s.workers.any (fun w => w.log.counts.contains .timeout) then 4 else 0

-- Deduplicate complete Lean states, never the smaller public projection.
-- Edges index the shared ITF command table and the destination node.
private def graph (session : Bool) : Except String (Json × Nat × Nat) := do
  let mut states := #[initial 2]
  let mut nodes := #[]
  let mut total := 0
  for i in [:10000] do
    let some s := states[i]? | break
    let mut edges := #[]
    for (cmd, input) in ITF.commands.zipIdx do
      let some t := transition session s cmd | continue
      let target := states.idxOf t
      if target == states.size then states := states.push t
      edges := edges.push (input, target)
    if edges.isEmpty && s.mode != .done then throw s!"deadlock: {repr s}"
    total := total + edges.size
    let replies := if s.mode == .active then
      some ([Cause.cancel, .deadline, .disk].map (stopCost session s)) else none
    nodes := nodes.push (Json.mkObj [("snapshot", snapshot s), ("exit", toJson (exitCode s)),
      ("stop_replies", toJson replies), ("edges", toJson edges)])
  unless nodes.size == states.size do throw "incomplete worker graph"
  let doc := Json.mkObj [("session", toJson session), ("nodes", .arr nodes),
    ("commands", toJson (ITF.commands.map ITF.dispatch))]
  return (doc, nodes.size, total)

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let mut output := ""
  for session in [false,true] do
    let (doc, n, m) ← IO.ofExcept (graph session)
    output := output ++ doc.compress ++ "\n"
    IO.println s!"session={session}: {n} states, {m} transitions"
  if write then IO.FS.writeFile path output
  else if (← IO.FS.readFile path) != output then
    IO.eprintln s!"stale worker settlement corpus: {path}"
    return 1
  return 0

end HoiminOracle.WorkerSettlement.Team.Audit

open HoiminOracle.WorkerSettlement.Team

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => Audit.corpus path true
  | ["--check", path] => Audit.corpus path false
  | ["--sensitivity"] => ITF.sensitivity
  | ["--check-quint", dir] => ITF.check dir
  | _ =>
    IO.eprintln "usage: generate_worker_settlement --output PATH | --check PATH | --sensitivity | --check-quint DIR"
    return 2
