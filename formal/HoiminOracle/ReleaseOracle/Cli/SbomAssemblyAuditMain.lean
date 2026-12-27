import ReleaseOracle.SbomAssemblyModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.SbomAssemblyAuditMain

open ReleaseOracle.SbomAssembly

private def six (first : Pair) : List Pair := first :: List.replicate 5 regular

private def differentClaim : Document := .json { regularReport with lock := some (.digest 1) }
private def noClaim : Document := .json { regularReport with lock := none }
private def differentStable : Pair := { regular with
  checkedReport := differentClaim
  lockRead := differentClaim
  hashedReport := differentClaim
}

private def writerFixtures : List (String × List Pair) := [
  ("stable_release", six regular),
  ("stable_common_claim_differs_from_captured_lock", List.replicate 6 differentStable),
  ("stable_disagreement", six differentStable),
  ("invalid_graph_at_validation", six {regular with checkedReport := invalidGraphReport}),
  ("invalid_graph_replaces_validated_document", six { regular with
    lockRead := invalidGraphReport, hashedReport := invalidGraphReport }),
  ("invalid_json_after_lock_read_is_hashable", six { regular with hashedReport := .badJson }),
  ("invalid_json_during_lock_read", six { regular with lockRead := .badJson }),
  ("missing_document_during_lock_read", six { regular with lockRead := .absent }),
  ("removed_claim_during_lock_read", six { regular with lockRead := noClaim }),
  ("valid_replacement_changes_consensus", six { regular with lockRead := differentClaim }),
  ("unanimous_malformed_claim_only_at_lock_read", List.replicate 6 { regular with lockRead := malformedLockReport 0 }),
  ("different_malformed_claims_remain_distinct", { regular with lockRead := malformedLockReport 1 } ::
    List.replicate 5 { regular with lockRead := malformedLockReport 0 }),
  ("unanimous_different_claim_only_at_lock_read", List.replicate 6 { regular with lockRead := differentClaim }),
  ("companion_asset_replaced_after_validation", six { regular with hashedAsset := .bytes 1 }),
  ("validated_report_empty_at_probe", six { regular with hashedReport := .empty, reportPassedProbe := false }),
  ("validated_asset_missing_at_probe", six { regular with hashedAsset := .absent, assetPassedProbe := false }),
  ("validated_asset_empty_after_positive_probe", six { regular with hashedAsset := .empty }),
  ("validated_report_removed_after_positive_probe", six { regular with hashedReport := .absent }),
  ("real_validation_accepts_binding_to_empty_asset_but_hashing_does_not", six {
    regular with
    checkedReport := .json { regularReport with declaredAsset := .empty }
    checkedAsset := .empty
    lockRead := .json { regularReport with declaredAsset := .empty }
    hashedReport := .json { regularReport with declaredAsset := .empty }
    hashedAsset := .empty
    assetPassedProbe := false }),
  ("second_read_error_precedes_disagreement", differentStable :: regular ::
    { regular with lockRead := noClaim } :: List.replicate 3 regular),
  ("companion_asset_differs_at_validation", six { regular with checkedAsset := .bytes 1 }),
  ("companion_asset_disappears_after_inventory", six { regular with checkedAsset := .absent }),
  ("report_disappears_after_inventory", six { regular with checkedReport := .absent })
]

private inductive Manifest | write | verifyChecked | verifyHashed | verifyMissing

private def manifestName : Manifest → String
  | .write => "write"
  | .verifyChecked => "verify_checked"
  | .verifyHashed => "verify_hashed"
  | .verifyMissing => "verify_missing"

private structure Fixture where
  id : String
  pairs : List Pair
  manifest : Manifest := .write

private def fixtures : List Fixture :=
  let replacedGraph := six { regular with hashedReport := invalidGraphReport }
  writerFixtures.map (fun (id, pairs) => Fixture.mk id pairs .write) ++
    [⟨"verify_accepts_manifest_of_replaced_graph", replacedGraph, .verifyHashed⟩,
     ⟨"verify_rejects_manifest_of_earlier_graph", replacedGraph, .verifyChecked⟩,
     ⟨"verify_requires_manifest", six regular, .verifyMissing⟩]

private def claimName : Claim → String
  | .digest value => s!"digest_{value}"
  | .malformed identity => s!"malformed_{identity}"

private def assetName : Asset → String
  | .bytes value => s!"bytes_{value}"
  | .empty => "empty"
  | .absent => "absent"
  | .fifo => "fifo"

private def documentJson : Document → Lean.Json
  | .json report => Lean.Json.mkObj [
    ("kind", .str "json"), ("revision", Lean.toJson report.revision),
    ("graph_ok", Lean.toJson report.graphOK),
    ("claim", (report.lock.map (.str ∘ claimName)).getD .null),
    ("declared_asset", .str (assetName report.declaredAsset))]
  | .badJson => Lean.Json.mkObj [("kind", .str "bad_json")]
  | .empty => Lean.Json.mkObj [("kind", .str "empty")]
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .fifo => Lean.Json.mkObj [("kind", .str "fifo")]

private def pairJson (pair : Pair) : Lean.Json := Lean.Json.mkObj [
  ("checked_report", documentJson pair.checkedReport), ("checked_asset", .str (assetName pair.checkedAsset)),
  ("lock_read", documentJson pair.lockRead), ("hashed_report", documentJson pair.hashedReport),
  ("hashed_asset", .str (assetName pair.hashedAsset)),
  ("report_passed_probe", Lean.toJson pair.reportPassedProbe),
  ("asset_passed_probe", Lean.toJson pair.assetPassedProbe)]

private def outcomeName : Except Error Claim → String
  | .ok claim => "accepted:" ++ claimName claim
  | .error .invalidReport => "invalid_report"
  | .error .unreadableLockClaim => "unreadable_lock_claim"
  | .error .differentLocks => "different_locks"
  | .error .unreadableHash => "unreadable_hash"
  | .error .manifestMismatch => "manifest_mismatch"
  | .error .snapshotUnavailable => "snapshot_unavailable"
  | .error .changedAfterValidation => "changed_after_validation"

private def evaluate (fixture : Fixture) (snapshot := false) : Except Error Claim := do
  let pairs ← if snapshot then capture fixture.pairs else .ok fixture.pairs
  match fixture.manifest with
  | .write => assemble pairs
  | .verifyChecked => verifyManifest pairs (some (checkedVersions fixture.pairs))
  | .verifyHashed => verifyManifest pairs (some (hashedVersions fixture.pairs))
  | .verifyMissing => verifyManifest pairs none

private def evaluateBound (fixture : Fixture) : Except Error Claim :=
  match fixture.manifest with
  | .write => assembleBound fixture.pairs
  | .verifyChecked => verifyBound fixture.pairs (some (checkedVersions fixture.pairs))
  | .verifyHashed => verifyBound fixture.pairs (some (hashedVersions fixture.pairs))
  | .verifyMissing => verifyBound fixture.pairs none

private def pairCorpus : String := String.join (fixtures.map fun fixture =>
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("pairs", .arr (fixture.pairs.map pairJson).toArray),
    ("manifest", .str (manifestName fixture.manifest)), ("expected", .str (outcomeName (evaluate fixture))),
    ("with_snapshot", .str (outcomeName (evaluate fixture true))),
    ("with_bound_digests", .str (outcomeName (evaluateBound fixture)))
  ]).compress ++ "\n")

private def fifoCases : List (String × Pair) := [
  ("sbom_report", { regular with checkedReport := .fifo }),
  ("sbom_asset", { regular with checkedAsset := .fifo }),
  ("checksum_report", { regular with hashedReport := .fifo }),
  ("checksum_asset", { regular with hashedAsset := .fifo })
]

private def fifoCorpus : String := String.join (fifoCases.flatMap fun (consumer, pair) =>
  [Manifest.write, .verifyChecked].map fun manifest =>
    let fixture := Fixture.mk s!"fifo_at_{consumer}_{manifestName manifest}" (six pair) manifest
    (Lean.Json.mkObj [("schema", Lean.toJson (1 : Nat)), ("id", .str fixture.id),
      ("fifo", .str consumer), ("manifest", .str (manifestName manifest)),
      ("with_bound_digests", .str (outcomeName (evaluateBound fixture)))]).compress ++ "\n")

private def corpus : String := pairCorpus ++ fifoCorpus

private def disagreesBeforeReadFailure (first : Claim) : List Pair → Bool
  | [] => false
  | pair :: rest => match readPair pair with
    | .ok claim => claim != first || disagreesBeforeReadFailure first rest
    | .error _ => false

private def compareImmediately (pairs : List Pair) : Except Error Claim :=
  match pairs with
  | first :: rest => match readPair first with
    | .ok claim => if disagreesBeforeReadFailure claim rest then .error .differentLocks else assemble pairs
    | .error error => .error error
  | [] => assemble pairs

private def variants : List (String × (List Pair → Except Error Claim)) := [
  ("use_lock_from_validation_read", fun pairs => assemble (pairs.map fun pair => { pair with lockRead := pair.checkedReport })),
  ("return_on_first_disagreement", compareImmediately),
  ("validate_the_hashed_versions", fun pairs =>
    if pairs.all (fun pair => validDocument pair.hashedReport pair.hashedAsset) then assemble pairs
    else .error .invalidReport),
  ("drop_unanimity", fun pairs => match readPairs pairs with
    | .ok (first :: _) => if pairs.all hashable then .ok first else .error .unreadableHash
    | _ => assemble pairs)
]

private def verifyWithLiveHashes (fixture : Fixture) : Except Error Claim :=
  let pairs := fixture.pairs.map fun pair => { frozen pair with
    hashedReport := pair.hashedReport, hashedAsset := pair.hashedAsset
    reportPassedProbe := pair.reportPassedProbe, assetPassedProbe := pair.assetPassedProbe }
  evaluate { fixture with pairs }

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale SBOM assembly corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, evaluate) in variants do
      if let some (id, _) := writerFixtures.find? (fun (_, pairs) => outcomeName (evaluate pairs) != outcomeName (assemble pairs)) then
        IO.println s!"{name}: {id}"
      else
        IO.eprintln s!"missed SBOM assembly variant: {name}"
        return 2
    let some witness := fixtures.find? (fun fixture =>
        match fixture.manifest with
        | .verifyChecked | .verifyHashed =>
          outcomeName (verifyWithLiveHashes fixture) != outcomeName (evaluate fixture true)
        | _ => false) | do
      IO.eprintln "missed snapshot variant: hash_live_paths_after_snapshot_validation"
      return 2
    IO.println s!"hash_live_paths_after_snapshot_validation: {witness.id}"
    let some witness := fixtures.find? (fun fixture =>
        match evaluateBound fixture, evaluate fixture with
        | .error .changedAfterValidation, .ok _ => true
        | _, _ => false) | do
      IO.eprintln "missed bound digest variant: accept_unchecked_digest"
      return 2
    IO.println s!"accept_unchecked_digest: {witness.id}"
    unless openInput .fifo (nonblocking := false) == .waitingForWriter &&
        openInput .fifo == .rejected do
      IO.eprintln "missed file open variant: wait_for_fifo_writer"
      return 2
    IO.println "wait_for_fifo_writer: fifo_at_checksum_asset_write"
    return 0
  | _ =>
    IO.eprintln "usage: generate_sbom_assembly --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.SbomAssemblyAuditMain

def main := ReleaseOracle.Cli.SbomAssemblyAuditMain.main
