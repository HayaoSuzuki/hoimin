import ReleaseOracle.SbomGraphModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SbomGraphAuditMain

open ReleaseOracle.SbomGraph

private def component (name : String) (version := "1.2.3") : Component :=
  { ref := name, name := name, version := version }

private def pythonMember := "hoimin-python"
private def coreMember := "hoimin-core"
private def vendorMember := "ruff_python_parser"

private def regular : Graph := {
  root := { component "hoimin-cli" with ref := "root" }
  components := [component coreMember, component vendorMember "0.0.25",
    component "stacker" "0.1.25", component pythonMember]
  rows := [⟨"root", [coreMember, pythonMember]⟩, ⟨coreMember, []⟩,
    ⟨vendorMember, ["stacker"]⟩, ⟨"stacker", []⟩,
    ⟨pythonMember, [coreMember, vendorMember]⟩]
}

private def graphWithEdges (ref : String) (targets : List String) : Graph :=
  { regular with rows := regular.rows.map (fun r => if r.ref == ref then { r with edges := targets } else r) }

private def withComponentChange (ref : String) (change : Component → Component) : Graph :=
  { regular with components := regular.components.map (fun c => if c.ref == ref then change c else c) }

private def nested := { regular with root := { regular.root with nested := ["nested-outer", "nested-inner"] } }

private def cycle := graphWithEdges coreMember ["root"]

private def detached : Graph := { regular with
  components := regular.components ++ [component "isolated-a", component "isolated-b"]
  rows := regular.rows ++ [⟨"isolated-a", ["isolated-b"]⟩, ⟨"isolated-b", ["isolated-a"]⟩]
}

private def fixtures : List (String × Graph) := [
  ("canonical_diamond", regular),
  ("reachable_cycle", cycle),
  ("root_self_edge", graphWithEdges "root" ["root", coreMember, pythonMember]),
  ("disconnected_cycle", detached),
  ("nested_components_without_rows", nested),
  ("nested_component_has_unexpected_row", { nested with rows := nested.rows ++ [⟨"nested-inner", []⟩] }),
  ("nested_component_has_dangling_edge", { nested with rows := (graphWithEdges coreMember ["nested-inner"]).rows }),
  ("deep_nested_reference_collides_with_top_level", { nested with root := { nested.root with nested := ["nested-outer", coreMember] } }),
  ("nested_reference_repeated_at_two_depths", { regular with root := { regular.root with nested := ["same-child", "same-child"] } }),
  ("nested_reference_repeated_across_direct_components", { regular with
    components := regular.components.map (fun c => if c.ref == coreMember || c.ref == pythonMember
      then { c with nested := ["shared-child"] } else c) }),
  ("duplicate_top_level_ref", withComponentChange pythonMember (fun c => { c with ref := coreMember })),
  ("missing_row", { regular with rows := regular.rows.filter (·.ref != "stacker") }),
  ("extra_row", { regular with rows := regular.rows ++ [⟨"extra", []⟩] }),
  ("extra_row_precedes_dangling_edge", { regular with
    rows := (graphWithEdges coreMember ["nonexistent"]).rows ++ [⟨"extra", []⟩] }),
  ("duplicate_row_precedes_extra_node", { regular with rows := regular.rows ++ [⟨coreMember, []⟩, ⟨"extra", []⟩] }),
  ("duplicate_edge", graphWithEdges pythonMember [coreMember, coreMember, vendorMember]),
  ("dangling_edge", graphWithEdges coreMember ["nonexistent"]),
  ("wrong_root_precedes_empty", { regular with root := { regular.root with version := "9.0.0" }, components := [] }),
  ("empty_top_level", { regular with components := [] }),
  ("missing_identity_precedes_table", { (withComponentChange coreMember (fun c => { c with cargoIdentity := false })) with rows := [] }),
  ("missing_vendor_cargo_identity", withComponentChange vendorMember (fun c => { c with cargoIdentity := false })),
  ("wrong_member_version", withComponentChange pythonMember (fun c => { c with version := "2.0.0" })),
  ("duplicate_workspace_member", withComponentChange "stacker" (fun c => { c with name := coreMember })),
  ("missing_vendor", withComponentChange vendorMember (fun c => { c with name := "ordinary-parser" })),
  ("duplicate_vendor", withComponentChange "stacker" (fun c => { c with name := vendorMember })),
  ("invalid_vendor", withComponentChange vendorMember (fun c => { c with vendorOK := false }))
]

private def componentJson (c : Component) : Lean.Json := Lean.Json.mkObj [
  ("ref", .str c.ref), ("name", .str c.name), ("version", .str c.version),
  ("cargo_identity", Lean.toJson c.cargoIdentity), ("nested", Lean.toJson c.nested),
  ("vendor_ok", Lean.toJson c.vendorOK)]

private def graphJson (graph : Graph) : Lean.Json := Lean.Json.mkObj [
  ("root", componentJson graph.root), ("components", .arr (graph.components.map componentJson).toArray),
  ("rows", .arr (graph.rows.map (fun row => Lean.Json.mkObj [
    ("ref", .str row.ref), ("edges", Lean.toJson row.edges)])).toArray)]

private def outcomeName : Outcome → String
  | .wrongRoot => "wrong_root"
  | .emptyGraph => "empty_graph"
  | .duplicateComponent => "duplicate_component"
  | .missingIdentity => "missing_identity"
  | .duplicateRow => "duplicate_row"
  | .wrongNodes => "wrong_nodes"
  | .badEdge => "bad_edge"
  | .unreachable => "unreachable"
  | .wrongMember member => "wrong_member:" ++ member
  | .wrongVendorCount => "wrong_vendor_count"
  | .badVendor => "bad_vendor"
  | .accepted => "accepted"

private def evaluate (graph : Graph) : Outcome := validate graph "1.2.3"

private def corpus : String := String.join (fixtures.map fun (id, graph) => (Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
  ("id", .str id), ("graph", graphJson graph), ("expected", .str (outcomeName (evaluate graph)))]).compress ++ "\n")

private def variants : List (String × (Graph → Outcome)) := [
  ("ignore_nested_references", fun graph => evaluate { graph with
    root := { graph.root with nested := [] }
    components := graph.components.map (fun c => { c with nested := [] }) }),
  ("ignore_nested_references_below_direct_components", fun graph => evaluate { graph with
    components := graph.components.map (fun c => { c with nested := [] }) }),
  ("silently_merge_dependency_rows", fun graph => evaluate { graph with
    rows := graph.rows.eraseDupsBy (fun a b => a.ref == b.ref) }),
  ("skip_reachability", fun graph => if evaluate graph == .unreachable then .accepted else evaluate graph)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale SBOM graph corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluateVariant) in variants do
      if let some witness := fixtures.find? (fun (_, graph) => evaluateVariant graph != evaluate graph) then
        IO.println s!"{name}: {witness.1}"
      else
        IO.eprintln s!"missed SBOM graph variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_sbom_graph --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SbomGraphAuditMain

def main := ReleaseOracle.Cli.SbomGraphAuditMain.main
