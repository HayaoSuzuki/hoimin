import ReleaseOracle.ReleaseTagPushModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseTagSnapshotAuditMain

open ReleaseOracle.ReleaseTagPush

private structure Fixture where
  id : String
  completes : Bool
  priorTag : Bool
  target : Nat

private def fixtures : List Fixture := [
  ⟨"frontier_only_then_complete", true, false, 3⟩,
  ⟨"frontier_only_at_exhaustion", false, false, 3⟩,
  ⟨"unrelated_prior_tag_does_not_match_frontier", false, true, 3⟩,
  ⟨"already_visible_tag_can_be_reused", false, true, 1⟩,
  ⟨"older_untagged_commit_is_superseded", false, false, 1⟩
]

private def Fixture.initial (fixture : Fixture) : Listing :=
  ⟨some 2, if fixture.priorTag then [(10, 1)] else []⟩

private def Fixture.later (fixture : Fixture) : Listing :=
  let current := fixture.initial
  if fixture.completes then { current with tags := (20, 2) :: current.tags } else current

private def run (policy : Listing → Nat → Nat → Proposal) (commit : Nat)
    (later : Listing) : Nat → Listing → Nat × Proposal
  | 0, current => (1, match policy current commit 10 with | .reuse tag => .reuse tag | _ => .reread)
  | left + 1, current =>
    match policy current commit 10 with
    | .reread =>
      let (reads, result) := run policy commit later left later
      (reads + 1, result)
    | result => (1, result)

private def tagName (version : Nat) : String := s!"v{version / 10}.0.{version % 10}"

private def production (listing : Listing) (commit floor : Nat) : Proposal := propose listing commit floor

private def expected (fixture : Fixture) (policy : Listing → Nat → Nat → Proposal) : Lean.Json :=
  let (reads, result) := run policy fixture.target fixture.later 2 fixture.initial
  let (outcome, tag) := match result with
    | .reuse version => ("reused", some (tagName version))
    | .superseded => ("superseded", none)
    | .reread => ("exhausted", none)
    | .push version => ("reserved", some (tagName version))
  Lean.Json.mkObj [("reads", Lean.toJson reads), ("outcome", .str outcome), ("tag", Lean.toJson tag)]

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("completes", .bool fixture.completes), ("prior_tag", .bool fixture.priorTag),
    ("target_prior", .bool (fixture.target == 1)), ("expected", expected fixture production)]

private def corpus : String := String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def variants : List (String × (Listing → Nat → Nat → Proposal)) := [
  ("trust_frontier_without_tag", fun listing commit floor => propose listing commit floor false),
  ("trust_any_stable_tag", fun listing commit floor => propose listing commit floor listing.tags.isEmpty),
  ("defer_before_looking_for_existing_tag", fun listing commit floor =>
    if frontierIsTagged listing then propose listing commit floor else .reread)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release tag snapshot corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture => expected fixture variant != expected fixture production) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release tag snapshot variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_tag_snapshot --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseTagSnapshotAuditMain

def main := ReleaseOracle.Cli.ReleaseTagSnapshotAuditMain.main
