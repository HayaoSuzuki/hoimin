import ReleaseOracle.ReleaseWheelStageModel
import ReleaseOracle.ReleaseAdmissionModel
import ReleaseOracle.SbomAssemblyModel

namespace ReleaseOracle.ReleaseStagedAssembly

open ReleaseWheelStage (CommandResult File Wheel)

structure Binding where
  name : String
  payload : List UInt8

inductive Result
  | skipped
  | rejectedInventory (error : ReleaseAdmission.Assembly)
  | unreadableWheel (name : String)
  | rejectedAssembly (error : SbomAssembly.Error)
  | manifest (names : List String)
  deriving DecidableEq, Repr

/-- The assembly model represents digests by equality of stable byte versions.
    The selected Linux wheel's name and contents must match its SBOM. -/
def boundPair (name : String) (file : File) (binding : Binding) : SbomAssembly.Pair :=
  let stated := if binding.payload.isEmpty then SbomAssembly.Asset.empty else .bytes 0
  let observed := match file with
    | .bytes [] => SbomAssembly.Asset.empty
    | .bytes data => .bytes (if data = binding.payload then 0 else 1)
    | _ => .absent
  let report := SbomAssembly.Document.json {
    SbomAssembly.regularReport with
    graphOK := name == binding.name
    declaredAsset := stated }
  { SbomAssembly.regular with
    checkedReport := report
    lockRead := report
    hashedReport := report
    checkedAsset := observed
    hashedAsset := observed
    assetPassedProbe := match file with | .bytes (_ :: _) => true | _ => false }

/-- Staged names are distinct and disjoint from the other platform outputs.
    The directory contents stay stable from admission through hashing. -/
def checksums (version : String) (stagedName : Wheel → String) (packaged : CommandResult)
    (binding : Binding) : Result :=
  if packaged.archive.outcome != .packaged || packaged.wheels.issue.isSome then .skipped
  else
    let staged := [Wheel.alpha, .beta, .gamma, .spare].filterMap fun wheel =>
      let file := packaged.wheels.files wheel
      if file = .absent then none else some (stagedName wheel, file)
    let supporting := ReleaseAdmission.supportingAssets version
    let pythonVersion := (ReleaseAdmission.packagingVersion version).getD version
    let platformWheels := [ReleaseAdmission.stableWheel pythonVersion .windows, ReleaseAdmission.stableWheel pythonVersion .macos]
    match ReleaseAdmission.assemble version (supporting ++ platformWheels ++ staged.map Prod.fst) with
    | .admitted [_, linuxWheel, _] =>
      let file := (staged.lookup linuxWheel).getD .absent
      if file = .directory then .unreadableWheel linuxWheel
      else
        let pairs := boundPair linuxWheel file binding :: List.replicate 5 SbomAssembly.regular
        match SbomAssembly.assemble pairs with
        | .error error => .rejectedAssembly error
        | .ok _ => .manifest ((supporting ++ platformWheels ++ [linuxWheel]).mergeSort (· ≤ ·))
    | error => .rejectedInventory error

theorem unsuccessful_stage_skips_assembly (version : String) (names : Wheel → String)
    (packaged : CommandResult) (binding : Binding)
    (failed : packaged.archive.outcome ≠ .packaged ∨ packaged.wheels.issue.isSome = true) :
    checksums version names packaged binding = .skipped := by
  rcases failed with failed | failed
  · cases status : packaged.archive.outcome <;> simp_all [checksums]
  · simp [checksums, failed]

theorem accepted_pair_requires_nonempty_bound_wheel (name : String) (file : File) (binding : Binding)
    (claim : SbomAssembly.Claim)
    (accepted : SbomAssembly.assemble (boundPair name file binding :: List.replicate 5 SbomAssembly.regular) = .ok claim) :
    name = binding.name ∧ file = .bytes binding.payload ∧ binding.payload ≠ [] := by
  obtain ⟨valid, _, readable⟩ := SbomAssembly.accepted_observed_every_pair _ claim accepted (boundPair name file binding) (by simp)
  cases file with
  | absent | directory => simp [boundPair, SbomAssembly.hashable, SbomAssembly.regular] at readable
  | bytes data =>
    cases data with
    | nil => simp [boundPair, SbomAssembly.hashable, SbomAssembly.regular] at readable
    | cons first rest =>
      cases binding with
      | mk expected payload =>
        by_cases same : first :: rest = payload
        · subst payload
          simp [boundPair, SbomAssembly.validDocument, SbomAssembly.regularReport,
            SbomAssembly.Document.kind, SbomAssembly.Asset.kind, SbomAssembly.FileKind.readable,
            SbomAssembly.openInput] at valid ⊢
          exact valid
        · cases payload <;> simp_all [boundPair, SbomAssembly.validDocument, SbomAssembly.regularReport]

end ReleaseOracle.ReleaseStagedAssembly
