import HoiminOracle.AnalysisScanITF

namespace HoiminOracle.AnalysisDiagnostics.Audit
open Lean (Json toJson)
open TransitionTrace (number tag)

private def inputs : List Input :=
  [Selection.ordinary, .selected, .emptySelection].flatMap fun selection =>
  [false, true].flatMap fun more =>
  [Spool.absent, .empty, .populated].flatMap fun spool =>
  [false, true].flatMap fun truncated =>
  [[], [1], [1,2], [1,1], [2,1,1,3]].map fun ds =>
    ⟨selection, more, spool, truncated, ds⟩

private def encodeInput (i : Input) : Json :=
  let mode := match i.selection with
    | .ordinary => "ordinary" | .selected => "selected" | .emptySelection => "empty"
  Json.mkObj [("selection", .str mode), ("more", toJson i.moreTargets),
    ("spool", tag (ITF.spool i.spool)), ("truncated", toJson i.truncated),
    ("diagnostics", toJson (i.diagnostics.map number))]

private def dispatch (e : Event) : Json :=
  match e with
  | .finish => tag "Finish"
  | .ack n => tag "Ack" (number n)
  | .stop r => tag (ITF.stopName r)

private structure Node where
  state : State
  sent : List Nat
  acks : List Nat
  deriving Repr, DecidableEq

-- Use every warning index in the input, even before the corresponding
-- effect is issued. Disabled events do not become graph edges.
private def graph (i : Input) : Except String (Json × Nat) := do
  let events := [Event.finish, .stop .cancel, .stop .deadline, .stop .failure] ++
    (List.range i.diagnostics.length).map Event.ack
  let mut nodes : Array Node := #[⟨.analyzing, [], []⟩]
  let mut rows := #[]
  let mut count := 0
  -- At most one waiting state and three interruption states per warning.
  for n in [:2 + 4 * i.diagnostics.length] do
    let some node := nodes[n]? | break
    let mut edges := #[]
    for e in events do
      let some c := step i node.state e | continue
      let dest : Node := ⟨c.state, node.sent ++ c.emitted.toList, node.acks ++ record e c.reply⟩
      let target := nodes.idxOf dest
      if target == nodes.size then nodes := nodes.push dest
      edges := edges.push (Json.mkObj [("dispatch", dispatch e),
        ("reply", .str (ITF.result c.reply)), ("target", toJson target)])
    count := count + edges.size
    rows := rows.push (Json.mkObj [("phase", tag (ITF.phase node.state)),
      ("issued", toJson (node.sent.map number)), ("acknowledged", number node.acks.length),
      ("exit", number (node.state.exit i)), ("edges", .arr edges)])
  unless nodes.size == rows.size do throw "incomplete diagnostic graph"
  return (.arr rows, count)

-- Different selection and spool inputs often induce identical graphs.
-- Keep all concrete inputs and share only byte-identical transition tables.
private def render : Except String (String × Nat × Nat) := do
  let mut groups : Array (Json × Array Json) := #[]
  let mut edges := 0
  for i in inputs do
    let (nodes, count) ← graph i
    edges := edges + count
    let index := groups.findIdx (fun group => group.1 == nodes)
    if let some (_, cases) := groups[index]? then
      groups := groups.set! index (nodes, cases.push (encodeInput i))
    else
      groups := groups.push (nodes, #[encodeInput i])
  let lines := groups.toList.map fun (nodes, cases) =>
    (Json.mkObj [("inputs", .arr cases), ("nodes", nodes)]).compress ++ "\n"
  return (String.join lines, groups.size, edges)

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let (expected, groups, edges) ← IO.ofExcept render
  if write then IO.FS.writeFile path expected
  else if (← IO.FS.readFile path) != expected then
    IO.eprintln s!"stale analysis diagnostics corpus: {path}"
    return 1
  IO.println s!"{inputs.length} analysis inputs, {groups} distinct graphs, {edges} transitions"
  return 0

end HoiminOracle.AnalysisDiagnostics.Audit

open HoiminOracle.AnalysisDiagnostics

namespace HoiminOracle.Cli.AnalysisDiagnosticsAuditMain

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => Audit.corpus path true
  | ["--check", path] => Audit.corpus path false
  | ["--check-quint", dir] => do
    let status ← ITF.check dir
    if status != 0 then return status
    Scan.Trace.check dir
  | ["--sensitivity"] => do
    let status ← ITF.sensitivity
    if status != 0 then return status
    Scan.Trace.sensitivity
  | _ =>
    IO.eprintln "usage: generate_analysis_diagnostics --output PATH | --check PATH | --check-quint DIR | --sensitivity"
    return 2

end HoiminOracle.Cli.AnalysisDiagnosticsAuditMain

def main := HoiminOracle.Cli.AnalysisDiagnosticsAuditMain.main
