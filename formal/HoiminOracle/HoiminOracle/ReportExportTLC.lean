import HoiminOracle.ReportExportWire

namespace HoiminOracle.ReportExport.TLC

-- TLC's DOT dump writes one state or edge per line. The report models
-- contain natural numbers, identifiers and UNIT, with no user strings.
-- Compare every field after removing layout whitespace. Fingerprints
-- serve only to resolve edges inside this particular TLC run.
private def normalize (raw : String) :=
  let text := ((raw.replace "\\n" "").replace "\\\"" "\"").replace "\\\\" "\\"
  text.replace " " ""

private def compare {S : Type} (g : Audit.Graph S) (encode : S → Wire.Snapshot)
    (lines : Array String) : Except String Unit := do
  let mut labels : Std.HashMap String Nat := ∅
  for (s, i) in g.nodes.zipIdx do
    let key := Wire.label (encode s)
    if key.isEmpty || labels.contains key then throw s!"ambiguous state label at {i}"
    labels := labels.insert key i
  let mut ids : Std.HashMap String Nat := ∅
  let mut edges := #[]
  for line in lines do
    if line.isEmpty then continue
    let c := line.front
    unless c.isDigit || c == '-' do
      if line.contains "->" then throw "unexpected edge format"
      continue
    let [key, data] := line.splitOn " [label=\"" | throw "missing DOT label"
    match key.splitOn " -> " with
    | [id] =>
      if ids.contains id || id.toInt?.isNone then throw s!"invalid state ID {id}"
      let first := data.endsWith "\",style = filled]"
      let raw ← if first then pure (data.dropEnd "\",style = filled]".length).toString
        else do
          let [v, _] := data.splitOn "\",tooltip=\"" | throw s!"invalid label at {id}"
          pure v
      let label := normalize raw
      let some i := labels[label]? | throw s!"unexpected or duplicate TLC state {label}"
      unless first == (i == 0) do throw s!"wrong initial marking at {id}"
      ids := ids.insert id i
      labels := labels.erase label
    | [src, dst] => edges := edges.push (src, dst)
    | _ => throw s!"invalid DOT edge {key}"
  unless labels.isEmpty do throw s!"TLC omitted {labels.size} states"
  let mut remaining := g.targets.map Array.toList
  for (src, dst) in edges do
    let some i := ids[src]? | throw s!"unknown source {src}"
    let some j := ids[dst]? | throw s!"unknown target {dst}"
    unless remaining[i]!.contains j do throw s!"unexpected TLC edge {src} → {dst}"
    remaining := remaining.modify i (·.erase j)
  unless remaining.all List.isEmpty do throw "TLC omitted at least one transition"

-- Swap the targets of x → y and y → z. The incoming and outgoing
-- counts of every node survive, but the second edge is now a self-loop.
private def swapTargets (lines : Array String) : Except String (Array String) := do
  let mut first := none
  for (line, i) in lines.zipIdx do
    let [key, data] := line.splitOn " [label=\"" | continue
    let [src, dst] := key.splitOn " -> " | continue
    match first with
    | none => first := some (i, src, dst, data)
    | some (j, x, y, original) =>
      if src == y && dst != y then
        let changed := lines.set! j (x ++ " -> " ++ dst ++ " [label=\"" ++ original)
        return changed.set! i (y ++ " -> " ++ y ++ " [label=\"" ++ data)
  throw "no consecutive graph edges to swap"

private def checkOne {S A : Type} [BEq S] [Hashable S] [Repr S] [Repr A]
    (p : Audit.Protocol S A) (encode : S → Wire.Snapshot) (dir : System.FilePath) : IO Unit := do
  let file := dir / s!"{p.name}.dot"
  let graph ← IO.ofExcept (Audit.explore p)
  let lines ← IO.FS.lines file
  if let .error msg := compare graph encode lines then throw (IO.userError s!"{file}: {msg}")
  let changed ← IO.ofExcept (swapTargets lines)
  match compare graph encode changed with
  | .error msg =>
    unless msg.startsWith "unexpected TLC edge" do throw (IO.userError msg)
  | .ok _ => throw (IO.userError s!"{file}: accepted swapped targets")
  IO.println s!"{p.name}: matched {graph.nodes.size} states, {graph.distinct} distinct edges"

def check (dir : System.FilePath) : IO UInt32 := do
  checkOne Audit.staging Wire.staging dir
  checkOne Audit.publication Wire.publication dir
  checkOne Audit.exporting Wire.exporting dir
  return 0

end HoiminOracle.ReportExport.TLC
