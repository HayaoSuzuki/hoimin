import ReleaseOracle.ReleaseAdmissionModel

namespace ReleaseOracle.ReleaseAttestation

open ReleaseAdmission

inductive Digest | original (name : String) | replacement
  deriving DecidableEq

abbrev View := String → Option Digest
abbrev Edit := String × Option Digest
abbrev Subjects := List (String × Digest)

def wheelNames (version : String) : List String :=
  platforms.map (stableWheel version)

def inventory (version : String) : List String :=
  "SHA256SUMS" :: supportingAssets version ++ wheelNames version

def applyEdits (view : View) (edits : List Edit) : View :=
  edits.foldl (fun prior (name, value) observed => if observed = name then value else prior observed) view

def subjects (names : List String) (view : View) : Subjects :=
  names.filterMap fun name => (view name).map (name, ·)

theorem subject_matches_the_selected_digest (names : List String) (approved : View)
    (name : String) (digest : Digest) :
    (name, digest) ∈ subjects names approved ↔ name ∈ names ∧ approved name = some digest := by
  simp only [subjects, List.mem_filterMap]
  constructor
  · rintro ⟨selected, member, found⟩
    cases read : approved selected with
    | none => simp [read] at found
    | some value =>
      simp [read] at found
      obtain ⟨rfl, rfl⟩ := found
      exact ⟨member, read⟩
  · rintro ⟨member, read⟩
    exact ⟨name, member, by simp [read]⟩

structure Signing where
  aggregate : Subjects
  wheels : List Subjects
  deriving DecidableEq

def sign (version : String) (approved beforeAggregate beforeWheels : View)
    (pinAggregate := true) (pinWheels := true) : Signing :=
  ⟨subjects (inventory version) (if pinAggregate then approved else beforeAggregate),
    (wheelNames version).map (fun name => subjects [name] (if pinWheels then approved else beforeWheels))⟩

theorem signing_is_independent_of_later_file_observations
    (version : String) (approved aggregate₁ aggregate₂ wheels₁ wheels₂ : View) :
    sign version approved aggregate₁ wheels₁ = sign version approved aggregate₂ wheels₂ := rfl

theorem wheel_signing_uses_one_approved_subject (version name : String) (approved local₁ local₂ : View)
    (wheel : name ∈ wheelNames version) (digest : Digest) (read : approved name = some digest) :
    [(name, digest)] ∈ (sign version approved local₁ local₂).wheels := by
  simp only [sign, ↓reduceIte, List.mem_map]
  exact ⟨name, wheel, by simp [subjects, read]⟩

def filesMatch (names : List String) (approved observed : View) : Bool :=
  names.all fun name => (approved name).isSome && approved name == observed name

theorem verification_matches_every_required_asset (names : List String) (approved observed : View)
    (verified : filesMatch names approved observed = true) (name : String) (required : name ∈ names) :
    (approved name).isSome = true ∧ approved name = observed name := by
  have matchAt := List.all_eq_true.mp verified name required
  simpa using matchAt

structure Schedule where
  beforeCapture : List Edit := []
  beforeAggregate : List Edit := []
  beforeWheels : List Edit := []
  beforeVerify : List Edit := []

structure Result where
  signing : Option Signing
  verified : Bool
  deriving DecidableEq

def evaluate (version : String) (approved : View) (schedule : Schedule)
    (pinAggregate := true) (pinWheels := true) (verifyInventory := true) : Result :=
  let names := inventory version
  let initial := applyEdits approved schedule.beforeCapture
  if !filesMatch names approved initial then ⟨none, false⟩
  else
    let beforeAggregate := applyEdits initial schedule.beforeAggregate
    let beforeWheels := applyEdits beforeAggregate schedule.beforeWheels
    let beforeVerify := applyEdits beforeWheels schedule.beforeVerify
    let signed := sign version approved beforeAggregate beforeWheels pinAggregate pinWheels
    -- The old loop visited visible paths and GitHub verifies each digest as a bundle member.
    let verified := if verifyInventory then filesMatch names approved beforeVerify
      else (beforeVerify "SHA256SUMS").isSome && (subjects names beforeVerify).all (fun (_, digest) =>
        signed.aggregate.any fun (_, signedDigest) => signedDigest == digest)
    ⟨some signed, verified⟩

end ReleaseOracle.ReleaseAttestation
