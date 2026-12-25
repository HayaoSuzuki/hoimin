import HoiminOracle.ManagedEnvironmentSparseHandoff
import Lean.Data.Json

namespace HoiminOracle.ManagedEnvironment.Sparse.Cases

open Lean (Json toJson)
open EnvironmentDisposal
open Contention (Command)

private abbrev Ticket := Fin 5

private def worker (i : Ticket) : Nat :=
  match i.val with
  | 1 => 0
  | 2 => 65537
  | 3 => 7
  | _ => 4294967295

private def draw (i : Ticket) := s!"ticket-{i.val}"

-- All five requests register before the first poll. The two requests
-- for the last worker have distinct roots and distinct destroy outcomes.
private def commands (order : List Ticket) : List (Command 5) :=
  (List.finRange 5).map (fun i => .act i .submit) ++ (order.flatMap fun i =>
    [.act i .poll, .act i .claim, .act i (.publish true), .act i .release, .act i .leave]) ++ [.close]

private def cases : List (List Ticket × List Ticket) := [
  ([0, 3, 2, 1, 4], [0, 1, 2, 3]),
  ([4, 2, 1, 0, 3], [0, 1, 2]),
  ([1, 2, 4, 3, 0], [2, 3, 4]),
  ([3, 0, 4, 1, 2], [1, 3, 4]),
  ([2, 1, 0, 3, 4], [4]),
  ([4, 3, 0, 2, 1], [4])]

private def label : Issue → String
  | .deferred => "deferred"
  | .awaitingReceipt => "awaiting_receipt"
  | .failed 75 => "failed:75"
  | _ => "unexpected"

private def row (order fail : List Ticket) : Option Json := do
  let cs := commands order
  let s ← Contention.run worker {} cs
  let ws := keys worker cs
  guard (s.sealed && Contention.active s == 0 && ws == [0, 7, 65537, 4294967295])
  let indices := List.finRange ws.length
  let owners := indices.map (ticket worker cs)
  guard (owners.all fun i => order.find? (fun j => worker j == worker i) == some i)
  let report := fun (t : Orphan.Model ws.length) =>
    (Report.collect (name worker cs draw) (Orphan.raw t)).map fun (id, issue) => (id, label issue)
  let step := fun (x : Batch.Command ws.length) => Orphan.Event.normal (.batch x)
  let submit := step (.submit true)
  let held ← Orphan.play { retry := { pool := EnvironmentHandoff.start _ } } [submit]
  let cut ← Orphan.play held (indices.reverse.map fun i => step (.cutoff i))
  let again ← Orphan.play cut [step .leave, step .acquire, submit]
  let finish := indices.reverse.flatMap fun i =>
    let code := if fail.contains (ticket worker cs i) then 75 else 0
    [step (.launch i), step (.finish i ⟨.exit code, true⟩)]
  let last ← Orphan.play again (finish ++ [step .leave])
  let later ← Orphan.play last [step .acquire]
  guard ((Orphan.advance later submit).isNone && report again == report held &&
    report last == report later && (report last).length == (owners.filter fail.contains).length)
  return Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
    ("worker", toJson ((List.finRange 5).map worker)), ("order", toJson (order.map Fin.val)),
    ("fail", toJson (fail.map Fin.val)), ("owners", toJson (owners.map Fin.val)),
    ("held", toJson (report held)), ("cut", toJson (report cut)), ("last", toJson (report last))]

private def rows := cases.filterMap fun (order, fail) => row order fail

def corpus := String.join (rows.map fun r => r.compress ++ "\n")

def sensitivity : Bool :=
  rows.length == 6 && (rows.map Json.compress).eraseDups.length == 6 &&
  cases.all fun (order, fail) =>
    let first := sources worker (commands order)
    let last := sources worker (commands order.reverse)
    first != last && first != order.filter first.contains &&
    (first.filter fail.contains).length != (last.filter fail.contains).length &&
    (first.map worker) != List.range first.length

end HoiminOracle.ManagedEnvironment.Sparse.Cases
