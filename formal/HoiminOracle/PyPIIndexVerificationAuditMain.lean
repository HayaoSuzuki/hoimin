import HoiminOracle.PyPIIndexVerificationModel
import Lean.Data.Json

open HoiminOracle.PyPIIndexVerification
open Lean (Json toJson)

private def normal : Wheel := {}

private def fixtures : List (String × List Wheel) := [
  ("all_snapshots_agree", [normal, normal, normal]),
  ("later_inventory_mismatch_precedes_first_download", [
    { normal with downloaded := .updated }, normal, { normal with reported := .updated }]),
  ("first_body_mismatch_skips_provenance_and_later_downloads", [
    { normal with downloaded := .updated }, normal, normal]),
  ("second_body_mismatch_retains_first_verification", [
    normal, { normal with downloaded := .updated }, normal]),
  ("changed_local_and_body_can_pass_with_old_inventory", [normal, changesAfterInventory, normal]),
  ("caught_when_provenance_still_names_old_bytes", [
    normal, { changesAfterInventory with statement := .original }, normal]),
  ("later_local_update_conflicts_with_original_subject", [
    normal, normal, { normal with atStatementCheck := .updated }]),
  ("later_local_update_cannot_change_downloaded_distribution", [
    normal, normal, { normal with atStatementCheck := .updated, statement := .updated }]),
  ("a_late_local_read_can_return_to_the_inventory_snapshot", [
    normal, { changesAfterInventory with atStatementCheck := .original }, normal]),
  ("all_observations_agree_on_replacement_content", [normal, {
    changesAfterInventory with reported := .updated, atInventory := .updated }, normal])
]

private def digestName : Digest → Json
  | .original => .str "original" | .updated => .str "updated"

private def wheelJson (wheel : Wheel) : Json := Json.mkObj [
  ("reported", digestName wheel.reported), ("at_inventory", digestName wheel.atInventory),
  ("downloaded", digestName wheel.downloaded), ("at_download_check", digestName wheel.atDownloadCheck),
  ("statement", digestName wheel.statement), ("at_statement_check", digestName wheel.atStatementCheck)]

private def resultName : Result → String
  | .inventoryMismatch => "inventory_mismatch"
  | .downloadMismatch => "download_mismatch"
  | .subjectMismatch => "subject_mismatch"
  | .distributionMismatch => "distribution_mismatch"
  | .verified => "verified"

private def operationName : Operation → String
  | .releaseMetadata => "release_metadata" | .localDigest => "local_digest"
  | .download => "download" | .downloadedDigest => "downloaded_digest"
  | .provenance => "provenance" | .verifyStatement => "verify_statement" | .verifyBuild => "verify_build"

private def corpus : String := String.join <| fixtures.map fun (id, wheels) =>
  let observed := verify wheels
  let events := observed.events.map fun (op, i) => Json.arr #[.str (operationName op), toJson i]
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str id),
    ("wheels", .arr (wheels.map wheelJson).toArray), ("expected", Json.mkObj [
      ("result", .str (resultName observed.result)), ("events", .arr events.toArray)])]).compress ++ "\n"

private def variants : List (String × (List Wheel → Observation)) := [
  ("ignore_inventory_digest", fun wheels => verify (wheels.map fun wheel => { wheel with reported := wheel.atInventory })),
  ("reuse_inventory_digest_for_download_check", fun wheels => verify (wheels.map fun wheel =>
    { wheel with atDownloadCheck := wheel.atInventory })),
  ("reuse_download_digest_for_statement_check", fun wheels => verify (wheels.map fun wheel =>
    { wheel with atStatementCheck := wheel.atDownloadCheck })),
  ("accept_statement_about_different_distribution", fun wheels =>
    let observed := verify wheels
    if observed.result = .distributionMismatch then { observed with result := .verified } else observed)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI index verification corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, broken) in variants do
      let some (id, _) := fixtures.find? (fun (_, wheels) => broken wheels != verify wheels) | do
        IO.eprintln s!"missed PyPI index verification variant: {name}"
        return 2
      IO.println s!"{name}: {id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_index_verification --output PATH | --check PATH | --sensitivity"
    return 2
