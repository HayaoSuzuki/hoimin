import HoiminOracle.SharedAdmissionCases
import HoiminOracle.SharedAdmissionTrace

namespace HoiminOracle.SharedAdmission.Graph

-- Follow the numbered edges that are sent to Rust. In particular the
-- index lookup here does not compute a successor with the model.
def location (graph : Array Node) (i : Nat) : Option Frame :=
  graph[i]?.map Node.state

def follow (graph : Array Node) (i : Nat) (op : Op) : Option Nat := do
  let node ← graph[i]?
  let edge ← node.edges.toList.find? (fun edge => decide (edge.1 = op))
  return edge.2

def traverse (graph : Array Node) (i : Nat) : List Op → Option Frame
  | [] => location graph i
  | op :: rest => (follow graph i op).bind fun j => traverse graph j rest

-- Check both enabled and disabled operations at each row. A separate
-- structural audit requires unique edge labels and valid forward indices.
def certificate (graph : Array Node) : Bool :=
  decide (location graph 0 = some (frame 1 {})) &&
  (List.range graph.size).all fun i => ops.all fun op =>
    decide ((follow graph i op).bind (location graph) =
      (location graph i).bind fun f => move f op)

variable {graph : Array Node}

theorem row_correct (checked : certificate graph = true) (i : Nat) (op : Op) :
    (follow graph i op).bind (location graph) =
      (location graph i).bind fun f => move f op := by
  by_cases valid : i < graph.size
  · simp only [certificate, Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq] at checked
    exact checked.2 i (List.mem_range.mpr valid) op (all_ops op)
  · have missing : graph[i]? = none := by simp [valid]
    simp [follow, location, missing]

theorem traversal_correct (checked : certificate graph = true) (route : List Op) (i : Nat) :
    traverse graph i route = (location graph i).bind fun f => walk f route := by
  induction route generalizing i with
  | nil => cases h : location graph i <;> simp [traverse, h, walk]
  | cons op rest ih =>
    simp only [traverse, ih, walk]
    have eq := row_correct checked i op
    rw [← Option.bind_assoc, eq, Option.bind_assoc]

theorem from_root (checked : certificate graph = true) (route : List Op) :
    traverse graph 0 route = walk (frame 1 {}) route := by
  rw [traversal_correct checked]
  simp only [certificate, Bool.and_eq_true, decide_eq_true_eq] at checked
  rw [checked.1]
  rfl

theorem table_frames (checked : certificate graph = true) (g : Frame) :
    (∃ d actions t, concrete d {} actions = some t ∧ frame d t = g) ↔
    ∃ route, traverse graph 0 route = some g := by
  simp only [from_root checked, exact_frames]

-- Corrupt the first edge while keeping its target in bounds. The
-- certificate must also detect an omitted edge at the same location.
def checkedTable : Bool := Id.run do
  let graph := explore
  let some root := graph[0]? | return false
  let some (op, target) := root.edges[0]? | return false
  let some (_, other) := root.edges[1]? | return false
  let missing := { root with edges := root.edges.extract 1 root.edges.size }
  let wrong := { root with edges := root.edges.setIfInBounds 0 (op, other) }
  return target != other && certificate graph &&
    !certificate (graph.setIfInBounds 0 missing) && !certificate (graph.setIfInBounds 0 wrong)

end HoiminOracle.SharedAdmission.Graph
