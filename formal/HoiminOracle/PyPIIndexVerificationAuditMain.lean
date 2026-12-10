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
  ("local_and_body_replacement_conflicts_with_inventory", [normal, changesAfterInventory, normal]),
  ("body_replacement_rejected_even_with_original_subject", [
    normal, { changesAfterInventory with statement := .original }, normal]),
  ("original_subject_survives_later_local_update", [
    normal, normal, { normal with atStatementCheck := .updated }]),
  ("replacement_subject_rejected_after_later_local_update", [
    normal, normal, { normal with atStatementCheck := .updated, statement := .updated }]),
  ("local_rollback_cannot_make_replacement_download_valid", [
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
  ("reread_local_wheel_during_verification", fun wheels => verify wheels false),
  ("ignore_download_digest", fun wheels => verify (wheels.map fun wheel => { wheel with downloaded := wheel.atInventory })),
  ("ignore_statement_digest", fun wheels => verify (wheels.map fun wheel => { wheel with statement := wheel.atInventory }))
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
      let some (id, _) := fixtures.find? (fun (_, wheels) => (broken wheels).result != (verify wheels).result) | do
        IO.eprintln s!"missed PyPI index verification variant: {name}"
        return 2
      IO.println s!"{name}: {id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_index_verification --output PATH | --check PATH | --sensitivity"
    return 2
