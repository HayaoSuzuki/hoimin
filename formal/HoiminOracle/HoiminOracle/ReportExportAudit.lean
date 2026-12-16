import HoiminOracle.ReportExportProofs
import Std.Data.HashMap

namespace HoiminOracle.ReportExport.Audit

structure Protocol (S A : Type) where
  name : String
  start : S
  actions : S → List A
  step : S → A → Option S
  safe : S → Bool
  terminal : S → Bool
  valid : S → S → Bool
  multiplicity : S → A → Nat := fun _ _ => 1

-- Check effects which a snapshot invariant alone cannot express.
def stable (s t : ReportPublication.State) : Bool :=
  (s.destination == .vacant || t.destination == s.destination) &&
  (s.command.isNone || t.command == s.command) &&
  (s.result == .pending || t.result == s.result) &&
  (s.result == .saved || t.result != .saved ||
    (s.phase == .checked && s.destination == .vacant && s.readback == s.good &&
      s.report.finalEvent && s.synced && s.report == t.report))

def publication : Protocol ReportPublication.State ReportPublication.Action := {
  name := "ReportPublication"
  start := {}
  actions := ReportPublication.actions
  step := ReportPublication.step
  safe := ReportPublication.safe
  terminal := fun s => !s.temporary && s.command.isSome
  valid := stable
  -- Quint chooses a report before choosing an action, even after start.
  multiplicity := fun _ a => match a with
    | .start .. => 1
    | _ => ReportPublication.reports.length
}

def ledger (s t : ReportStaging.State) : Bool :=
  (t.published == s.published ||
    (s.pending == 0 && s.staged == t.published && t.staged == 0)) &&
  (t.staged ≥ s.staged || (t.staged == 0 && s.pending == 0 &&
    (s.phase == .failed || t.published == s.staged))) &&
  (t.staged ≤ s.staged || (t.staged ≤ s.staged + s.pending && t.pending == 0))

def staging : Protocol ReportStaging.State ReportStaging.Action := {
  name := "ReportStagingBudget"
  start := {}
  actions := ReportStaging.actions
  step := ReportStaging.step ReportStaging.standalone
  safe := ReportStaging.safe ReportStaging.standalone
  terminal := fun s => s.phase == .published || (s.phase == .failed && s.staged == 0)
  valid := ledger
  -- Three byte counts and five samples are chosen independently.
  multiplicity := fun s a => match a with
    | .reserve .. => 1
    | .feed .. => ReportStaging.samples.length
    -- For a failed full-length write both disjuncts of
    -- "not(passed) or written == pending" generate the same TLC edge.
    | .settle n false => (if n == s.pending then 2 else 1) * 3 * ReportStaging.samples.length
    | _ => 3 * ReportStaging.samples.length
}

def exporting : Protocol State Action := {
  name := "ReportExport"
  start := {}
  actions := fun _ => actions
  step
  safe
  terminal := fun s => s.operation == .idle && !s.output.temporary && s.alias != .owned &&
    (s.output.command.isSome || s.unconfirmed.isSome)
  valid := fun s t => stable s.output t.output && ledger s.budget t.budget &&
    (s.unconfirmed.isNone || s.unconfirmed == t.unconfirmed) &&
    (s.operation != .installing || t.operation != .installing ||
      (s.budget == t.budget && t.output.temporary)) &&
    (s.operation == .idle || t.operation == .idle || s.operation == t.operation)
}

-- Distinct successor sets suffice for acyclicity. Longest paths count
-- changes, including cleanup after command return, without a time bound.
private def longest (edges : Array (Array Nat)) : Except String Nat := do
  let mut indegree := Array.replicate edges.size 0
  for targets in edges do
    for t in targets do indegree := indegree.modify t (· + 1)
  let mut ready := #[0]
  let mut depth := Array.replicate edges.size 0
  let mut result := 0
  for i in [:edges.size] do
    let some n := ready[i]? | throw "cycle in report graph"
    let d := depth[n]! + 1
    for t in edges[n]! do
      indegree := indegree.modify t (· - 1)
      depth := depth.modify t (max d)
      if indegree[t]! == 0 then ready := ready.push t
      result := max result d
  return result

structure Counts where
  states : Nat
  generated : Nat
  depth : Nat
  deriving Repr, DecidableEq

structure Graph (S : Type) where
  nodes : Array S
  targets : Array (Array Nat)
  counts : Counts
  enabled : Nat
  distinct : Nat
  longestPath : Nat

-- Compare whole states on hash collisions. The depth reported by TLC
-- counts the initial state, and generated includes repeated successors.
def explore {S A : Type} [BEq S] [Hashable S] [Repr S] [Repr A]
    (p : Protocol S A) : Except String (Graph S) := do
  let mut nodes := #[p.start]
  let mut seen := (∅ : Std.HashMap S Nat).insert p.start 0
  let mut graph := #[]
  let mut levels := #[1]
  let mut generated := 1
  let mut transitions := 0
  let mut unique := 0
  for i in [:10000] do
    let some s := nodes[i]? | break
    unless p.safe s do throw s!"unsafe {p.name} state {repr s}"
    let mut targets := #[]
    for a in p.actions s do
      let some t := p.step s a | continue
      unless p.valid s t do throw s!"bad effect {repr a} at {repr s} → {repr t}"
      let copies := p.multiplicity s a
      generated := generated + copies
      transitions := transitions + 1
      let id := seen[t]?.getD nodes.size
      if id == nodes.size then
        nodes := nodes.push t
        levels := levels.push (levels[i]! + 1)
        seen := seen.insert t id
      for _ in [:copies] do targets := targets.push id
    unless targets.isEmpty == p.terminal s do throw s!"unexpected terminal status at {repr s}"
    graph := graph.push targets
    unique := unique + targets.toList.eraseDups.length
  unless graph.size == nodes.size do throw s!"incomplete {p.name} graph"
  return ⟨nodes, graph, ⟨nodes.size, generated, levels.back!⟩, transitions, unique, ← longest graph⟩

def checkOne {S A : Type} [BEq S] [Hashable S] [Repr S] [Repr A]
    (p : Protocol S A) (expected : Counts) : IO Unit := do
  let ⟨_, _, actual, inputs, edges, length⟩ ← IO.ofExcept (explore p)
  IO.println s!"{p.name}: {repr actual}, {inputs} inputs, {edges} distinct edges, longest {length}"
  unless actual == expected do throw (IO.userError s!"expected TLC counts {repr expected}")

def check : IO Unit := do
  checkOne publication ⟨1355, 9726, 11⟩
  checkOne staging ⟨176, 4981, 8⟩
  checkOne exporting ⟨4233, 7903, 19⟩

end HoiminOracle.ReportExport.Audit
