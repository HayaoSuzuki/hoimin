import ReleaseOracle.ReleaseAttestationModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseAttestationAuditMain

open ReleaseOracle ReleaseOracle.ReleaseAttestation
open Lean (Json toJson)

private def version := "1.2.3"
private def windows := ReleaseAdmission.stableWheel version .windows
private def linux := ReleaseAdmission.stableWheel version .linux
private def macos := ReleaseAdmission.stableWheel version .macos
private def archive := "hoimin-v1.2.3-windows-x86_64.zip"
private def manifest := "SHA256SUMS"
private def approved (name : String) : Option Digest := some (.original name)

private def fixtures : List (String × Schedule) := [
  ("verified_manifest_and_all_wheels", {}),
  ("assets_changed_before_checksum_validation_block_signing", { beforeCapture := [(archive, some .replacement)] }),
  ("manifest_changed_before_checksum_validation_blocks_signing", { beforeCapture := [(manifest, some .replacement)] }),
  ("aggregate_does_not_sign_changed_archive", { beforeAggregate := [(archive, some .replacement)] }),
  ("aggregate_does_not_sign_changed_manifest", { beforeAggregate := [(manifest, some .replacement)] }),
  ("wheel_uses_approved_digest_even_if_restored_before_verification", {
    beforeWheels := [(windows, some .replacement)], beforeVerify := [(windows, approved windows)] }),
  ("all_three_wheels_keep_approved_digests", {
    beforeWheels := [(windows, some .replacement), (linux, some .replacement), (macos, some .replacement)] }),
  ("missing_wheel_remains_required_for_final_verification", { beforeVerify := [(linux, none)] }),
  ("missing_archive_is_not_omitted_from_signing", { beforeAggregate := [(archive, none)] }),
  ("restored_archive_matches_its_approved_subject", {
    beforeAggregate := [(archive, none)], beforeVerify := [(archive, approved archive)] }),
  ("swapped_wheels_fail_even_if_both_digests_are_in_the_bundle", {
    beforeVerify := [(windows, approved linux), (linux, approved windows)] })
]

private def digestName (name : String) : Digest → String
  | .original source => if source == name then "original" else s!"from:{source}"
  | .replacement => "replacement"

private def editsJson (edits : List Edit) : Json :=
  Json.mkObj (edits.map fun (name, digest) => (name, .str (digest.map (digestName name) |>.getD "missing")))

private def subjectsJson (subjects : Subjects) : Json :=
  Json.mkObj (subjects.map fun (name, digest) => (name, .str (digestName name digest)))

private def fixtureJson (id : String) (schedule : Schedule) : Json :=
  let expected := evaluate version approved schedule
  let signing := match expected.signing with
    | none => []
    | some result => (result.aggregate :: result.wheels).map subjectsJson
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str id),
    ("changes", Json.mkObj [
      ("before_capture", editsJson schedule.beforeCapture), ("before_aggregate", editsJson schedule.beforeAggregate),
      ("before_wheels", editsJson schedule.beforeWheels), ("before_verify", editsJson schedule.beforeVerify)]),
    ("expected", Json.mkObj [
      ("captured", toJson expected.signing.isSome), ("signed", .arr signing.toArray),
      ("verified", toJson expected.verified)])]

private def corpus : String :=
  String.join (fixtures.map fun (id, schedule) => (fixtureJson id schedule).compress ++ "\n")

private def variants : List (String × (Schedule → Result)) := [
  ("rehashes_aggregate_paths", fun schedule => evaluate version approved schedule false),
  ("rehashes_individual_wheels", fun schedule => evaluate version approved schedule true false),
  ("only_verifies_visible_paths", fun schedule => evaluate version approved schedule true true false)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus; return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release attestation corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, variant) in variants do
      let some (id, _) := fixtures.find? (fun (_, schedule) =>
        variant schedule != evaluate version approved schedule) | do
        IO.eprintln s!"missed release attestation variant: {label}"
        return 2
      IO.println s!"{label}: {id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_attestation --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseAttestationAuditMain

def main := ReleaseOracle.Cli.ReleaseAttestationAuditMain.main
