namespace HoiminOracle.PyPIArtifactHandoff

inductive Entry | wheel (platform : Nat) | attestation (platform : Nat)
  deriving DecidableEq, Repr

inductive Layout | complete | missingWheel | missingAttestation
  deriving DecidableEq, Repr

inductive Digest | matches | mismatches | missing | notFound
  deriving DecidableEq, Repr

inductive Status | downloaded | digestError | notFound
  deriving DecidableEq, Repr

inductive Inspection | blocked | absent | verified | stagedWheelCount
  deriving DecidableEq, Repr

structure Download where
  status : Status
  entries : List Entry
  reportsOutput : Bool
  requested : Bool
  deriving DecidableEq, Repr

def entries (layout : Layout) : List Entry :=
  let first := [Entry.wheel 0, .attestation 0, .wheel 1, .attestation 1]
  first ++ match layout with
  | .complete => [.wheel 2, .attestation 2]
  | .missingWheel => [.attestation 2]
  | .missingAttestation => [.wheel 2]

/-- The pinned action validates the digest after extraction. A record with
    no digest supplies no expected hash. The modeled archives are valid ZIPs. -/
def receive (digest : Digest) (layout : Layout) : Download :=
  match digest with
  | .notFound => ⟨.notFound, [], false, false⟩
  | .mismatches => ⟨.digestError, entries layout, false, true⟩
  | .matches | .missing => ⟨.downloaded, entries layout, true, true⟩

def wheelCount (files : List Entry) : Nat :=
  (files.filter fun | .wheel _ => true | .attestation _ => false).length

/-- A metadata 404 in inspection happens before any local inventory checks.
    A visible release here supplies valid wheel bytes and attestations. -/
def inspect (download : Download) (visible : Bool) : Inspection :=
  if download.status ≠ .downloaded then .blocked
  else if !visible then .absent
  else if wheelCount download.entries ≠ 3 then .stagedWheelCount
  else .verified

def uploadEligible (observed : Inspection) : Bool := observed == .absent

theorem digest_mismatch_blocks_inspection_after_extraction (layout : Layout) (visible : Bool) :
    (receive .mismatches layout).entries = entries layout ∧
      (receive .mismatches layout).reportsOutput = false ∧
      inspect (receive .mismatches layout) visible = .blocked := by
  simp [receive, inspect]

theorem valid_archive_digest_does_not_establish_wheel_completeness :
    wheelCount (receive .matches .missingWheel).entries = 2 ∧
      uploadEligible (inspect (receive .matches .missingWheel) false) = true ∧
      inspect (receive .matches .missingWheel) true = .stagedWheelCount := by decide

theorem raw_archive_hash_is_independent_of_local_attestation_presence :
    (receive .matches .missingAttestation).reportsOutput = true ∧
      Entry.attestation 2 ∉ (receive .matches .missingAttestation).entries ∧
      inspect (receive .matches .missingAttestation) true = .verified := by decide

end HoiminOracle.PyPIArtifactHandoff
