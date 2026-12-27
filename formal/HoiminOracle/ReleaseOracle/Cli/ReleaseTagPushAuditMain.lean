import ReleaseOracle.ReleaseTagPushModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseTagPushAuditMain

open ReleaseOracle.ReleaseTagPush

private structure Fixture where
  id : String
  frontier : Option Nat
  tags : List (Nat × Nat)
  request : Request
  intervening : List Request := []

private def fixtures : List Fixture := [
  ⟨"send_both", some 1, [], ⟨some 1, 2, 1⟩, []⟩,
  ⟨"create_both_from_empty", none, [], ⟨none, 1, 1⟩, []⟩,
  ⟨"same_target_before_receive", some 1, [], ⟨some 1, 2, 1⟩, [⟨some 1, 2, 2⟩]⟩,
  ⟨"omitted_frontier_advances", some 2, [], ⟨some 1, 2, 1⟩, [⟨some 2, 3, 2⟩]⟩,
  ⟨"same_tag_created_before_receive", some 2, [], ⟨some 1, 2, 1⟩, [⟨some 2, 2, 1⟩]⟩,
  ⟨"tag_conflict_blocks_frontier", some 1, [], ⟨some 1, 2, 1⟩, [⟨some 1, 1, 1⟩]⟩,
  ⟨"unrelated_tag_is_preserved", some 1, [], ⟨some 1, 2, 1⟩, [⟨some 1, 1, 2⟩]⟩,
  ⟨"stale_at_advertisement", some 2, [], ⟨some 1, 3, 1⟩, []⟩,
  ⟨"conflict_at_advertisement", some 1, [(1, 1)], ⟨some 1, 2, 1⟩, []⟩,
  ⟨"omit_both", some 2, [(1, 2)], ⟨some 1, 2, 1⟩, []⟩,
  ⟨"omit_existing_tag_only", some 1, [(1, 2)], ⟨some 1, 2, 1⟩, []⟩,
  ⟨"omitted_tag_does_not_hide_frontier_conflict", some 1, [(1, 2)], ⟨some 1, 2, 1⟩,
    [⟨some 1, 3, 2⟩]⟩,
  ⟨"retry_installs_same_proposal_before_late_receive", none, [], ⟨none, 2, 1⟩,
    [⟨none, 2, 1⟩]⟩,
  ⟨"older_release_and_new_version_retry_precede_late_receive", none, [], ⟨none, 2, 1⟩,
    [⟨none, 1, 2⟩, ⟨some 1, 2, 3⟩]⟩
]

private def Fixture.advertised (fixture : Fixture) : Remote :=
  ⟨fixture.frontier, fun version => (fixture.tags.find? (·.1 == version)).map Prod.snd⟩

private def Fixture.afterIntervening (fixture : Fixture) : Option Remote :=
  fixture.intervening.foldlM push fixture.advertised

private def Fixture.current (fixture : Fixture) : Remote :=
  fixture.afterIntervening.getD fixture.advertised

private def Fixture.versions (fixture : Fixture) : List Nat :=
  (fixture.request.version ::
    (fixture.intervening.map Request.version ++ fixture.tags.map Prod.fst)).eraseDups

private def valid (fixture : Fixture) : Bool :=
  fixture.intervening.isEmpty || (fixture.afterIntervening.isSome &&
    ((select fixture.advertised fixture.request).map (fun c => c.updateFrontier || c.createTag)).getD false)

private def requestJson (request : Request) : Lean.Json :=
  Lean.Json.mkObj [
    ("lease", Lean.toJson request.observedFrontier), ("commit", Lean.toJson request.commit),
    ("version", Lean.toJson request.version)]

private def updateJson (ref : String) (old : Option Nat) (new : Nat) : Lean.Json :=
  Lean.Json.mkObj [("ref", .str ref), ("old", Lean.toJson old), ("new", Lean.toJson new)]

private def tagName (version : Nat) : String := s!"refs/tags/v{version}.0.0"
private def frontierName : String := "refs/heads/hoimin-release-state"

private def refUpdates (commands : Option Commands) : List Lean.Json :=
  match commands with
  | none => []
  | some c =>
    (if c.updateFrontier then [updateJson frontierName c.request.observedFrontier c.request.commit] else []) ++
    (if c.createTag then [updateJson (tagName c.request.version) none c.request.commit] else [])

private def tagsJson (tags : List (Nat × Nat)) : Lean.Json :=
  Lean.Json.mkObj (tags.map fun (version, commit) => (tagName version, Lean.toJson commit))

private def observation (versions : List Nat) (accepted : Bool) (remote : Remote) : Lean.Json :=
  Lean.Json.mkObj [
    ("accepted", Lean.toJson accepted), ("frontier", Lean.toJson remote.frontier),
    ("tags", tagsJson (versions.filterMap fun v => (remote.tag v).map (v, ·)))]

private def expected (fixture : Fixture) : Lean.Json :=
  let result := pushBetween fixture.advertised fixture.current fixture.request
  observation fixture.versions result.isSome (result.getD fixture.current)

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson (2 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("advertised", Lean.Json.mkObj [
      ("frontier", Lean.toJson fixture.frontier), ("tags", tagsJson fixture.tags)]),
    ("request", requestJson fixture.request),
    ("intervening", .arr (fixture.intervening.map requestJson).toArray),
    ("sent", .arr (refUpdates (select fixture.advertised fixture.request)).toArray),
    ("expected", expected fixture)]

private def corpus : String :=
  String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def variants : List (String × (Fixture → Lean.Json)) := [
  ("reselect_at_receive", fun fixture =>
    let result := push fixture.current fixture.request
    observation fixture.versions result.isSome (result.getD fixture.current)),
  ("rewrite_omitted_frontier", fun fixture =>
    let result := pushBetween fixture.advertised fixture.current fixture.request
    let rewritten := result.map fun remote => { remote with frontier := some fixture.request.commit }
    observation fixture.versions result.isSome (rewritten.getD fixture.current)),
  ("apply_frontier_before_tag_validation", fun fixture =>
    let commands := select fixture.advertised fixture.request
    let result := commands.bind (receive fixture.current)
    let prematurelyUpdated := if (commands.map Commands.updateFrontier).getD false &&
        fixture.current.frontier == fixture.request.observedFrontier then
      { fixture.current with frontier := some fixture.request.commit }
    else fixture.current
    observation fixture.versions result.isSome (result.getD prematurelyUpdated))
]

def main (args : List String) : IO UInt32 := do
  unless fixtures.all valid do
    IO.eprintln "invalid interleaving in release push corpus"
    return 2
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release push corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture => variant fixture != expected fixture) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release push variant: {name}"
        return 2
    return 0
  | ["--stats"] =>
    IO.println s!"cases={fixtures.length} interleavings={(fixtures.filter (!·.intervening.isEmpty)).length}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_tag_push --output PATH | --check PATH | --sensitivity | --stats"
    return 2

end ReleaseOracle.Cli.ReleaseTagPushAuditMain

def main := ReleaseOracle.Cli.ReleaseTagPushAuditMain.main
