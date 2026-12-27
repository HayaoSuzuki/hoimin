import ReleaseOracle.ReleaseAncestryModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseAncestryAuditMain

open ReleaseOracle.ReleaseAncestry

private structure Fixture where
  id : String
  candidate : Nat
  cuts : List Nat
  released : Nat := 1

private def fixtures : List Fixture := [
  ⟨"full_history_reaches_released_commit", 2, [], 1⟩,
  ⟨"full_history_is_divergent", 3, [], 1⟩,
  ⟨"shallow_tip_hides_ancestor", 2, [2], 1⟩,
  ⟨"shallow_divergence_is_unproven", 3, [3], 1⟩,
  ⟨"unrelated_cut_still_proves_divergence", 3, [2], 1⟩,
  ⟨"one_visible_merge_parent_is_enough", 4, [3], 1⟩,
  ⟨"cut_below_merge_hides_ancestor", 4, [2], 1⟩,
  ⟨"known_shallow_commit_is_its_own_ancestor", 2, [2], 2⟩
]

private def Fixture.seen (fixture : Fixture) : List Nat := walk fixture.cuts 5 fixture.candidate

private def verdictName : Verdict → String
  | .eligible => "eligible"
  | .skipped => "skipped"
  | .incomplete => "incomplete"

private def Fixture.verdict (fixture : Fixture) : Verdict :=
  classify fixture.seen fixture.cuts fixture.released

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("parents", Lean.toJson ([0, 1, 2, 3, 4].map parents)),
    ("candidate", Lean.toJson fixture.candidate), ("released", Lean.toJson fixture.released),
    ("cuts", Lean.toJson fixture.cuts),
    ("full_ancestor", .bool ((walk [] 5 fixture.candidate).contains fixture.released)),
    ("visible_ancestor", .bool (fixture.seen.contains fixture.released)),
    ("reachable_cuts", Lean.toJson (fixture.cuts.filter fixture.seen.contains)),
    ("verdict", .str (verdictName fixture.verdict))]

private def corpus : String := String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def variants : List (String × (Fixture → Verdict)) := [
  ("trust_negative_from_shallow_history", fun f => classify f.seen [] f.released),
  ("reject_negative_with_any_cut", fun f =>
    if f.seen.contains f.released then .eligible else if f.cuts.isEmpty then .skipped else .incomplete),
  ("check_cuts_before_positive", fun f =>
    if f.cuts.any f.seen.contains then .incomplete else classify f.seen [] f.released)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release ancestry corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture => variant fixture != fixture.verdict) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release ancestry variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_ancestry --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseAncestryAuditMain

def main := ReleaseOracle.Cli.ReleaseAncestryAuditMain.main
