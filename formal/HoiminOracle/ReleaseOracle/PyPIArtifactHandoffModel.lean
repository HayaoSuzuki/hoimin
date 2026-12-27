namespace ReleaseOracle.PyPIArtifactHandoff

inductive Entry | wheel (platform : Nat) | attestation (platform : Nat) | unexpected
  deriving DecidableEq, Repr

inductive Layout | complete | missingWheel | missingAttestation | wrongPlatform | extraDistribution
  deriving DecidableEq, Repr

inductive Digest | matches | mismatches | missing | notFound
  deriving DecidableEq, Repr

inductive Status | downloaded | digestError | notFound
  deriving DecidableEq, Repr

inductive Inspection | blocked | absent | verified | stagedWheelCount | invalidUploadLayout
  | invalidBuildAttestation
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
  | .wrongPlatform => [.wheel 3, .attestation 3]
  | .extraDistribution => [.wheel 2, .attestation 2, .unexpected]

/-- The pinned action validates the digest after extraction. A record with
    no digest supplies no expected hash. The modeled archives are valid ZIPs. -/
def receiveEntries (digest : Digest) (files : List Entry) : Download :=
  match digest with
  | .notFound => ⟨.notFound, [], false, false⟩
  | .mismatches => ⟨.digestError, files, false, true⟩
  | .matches | .missing => ⟨.downloaded, files, true, true⟩

def receive (digest : Digest) (layout : Layout) : Download := receiveEntries digest (entries layout)

def wheelCount (files : List Entry) : Nat :=
  (files.filter fun | .wheel _ => true | _ => false).length

/-- A metadata 404 in inspection happens before any local inventory checks.
    A visible release here supplies valid wheel bytes and attestations. -/
def inspect (download : Download) (visible : Bool) : Inspection :=
  if download.status ≠ .downloaded then .blocked
  else if !visible then .absent
  else if wheelCount download.entries ≠ 3 then .stagedWheelCount
  else .verified

def uploadEligible (observed : Inspection) : Bool := observed == .absent

/-- The staged directory contains one wheel and one build attestation per
    required platform, with no extra entries. The consumer observes each
    path at most once after extraction. -/
def uploadLayoutValid (files : List Entry) : Bool :=
  files.length == (entries .complete).length && (entries .complete).all files.contains

theorem upload_layout_rejects_missing_required_entry (files : List Entry) (file : Entry)
    (required : file ∈ entries .complete) (missing : file ∉ files) : uploadLayoutValid files = false := by
  cases accepted : uploadLayoutValid files with
  | false => rfl
  | true =>
    have allPresent := (Bool.and_eq_true_iff.mp accepted).2
    have present := (List.all_eq_true.mp allPresent) file required
    exact False.elim (missing (List.contains_iff_mem.mp present))

/-- The inventory check runs after an absent-release verdict and
    before exposing permission to publish. An existing-release verification
    still uses the index's attestations. -/
def inspectWithUploadLayoutCheck (download : Download) (visible : Bool) : Inspection :=
  match inspect download visible with
  | .absent => if uploadLayoutValid download.entries then .absent else .invalidUploadLayout
  | observed => observed

theorem guarded_upload_requires_absence_and_exact_layout (download : Download) (visible : Bool) :
    uploadEligible (inspectWithUploadLayoutCheck download visible) = true ↔
      inspect download visible = .absent ∧ uploadLayoutValid download.entries = true := by
  cases reply : inspect download visible <;>
    simp [inspectWithUploadLayoutCheck, reply, uploadEligible]

theorem guard_preserves_existing_release_inspection (download : Download) :
    inspectWithUploadLayoutCheck download true = inspect download true := by
  by_cases available : download.status = .downloaded
  · by_cases count : wheelCount download.entries = 3 <;>
      simp [inspectWithUploadLayoutCheck, inspect, available, count]
  · simp [inspectWithUploadLayoutCheck, inspect, available]

inductive BuildEvidence
  | valid | malformed | wrongWheel | wrongDigest | wrongPredicate | badSignature | wrongCommit
  deriving DecidableEq, Repr

def verifiedBuilds (evidence : Nat → BuildEvidence) : Bool :=
  ([0, 1, 2] : List Nat).all fun platform => evidence platform == .valid

/-- Evidence abstracts the outcome of parsing the statement, comparing the
    single subject, and verifying its signature and original signer identity. -/
def inspectWithVerifiedBuilds (download : Download) (visible : Bool)
    (evidence : Nat → BuildEvidence) : Inspection :=
  match inspectWithUploadLayoutCheck download visible with
  | .absent => if verifiedBuilds evidence then .absent else .invalidBuildAttestation
  | observed => observed

theorem upload_requires_every_original_build (download : Download) (visible : Bool)
    (evidence : Nat → BuildEvidence) :
    uploadEligible (inspectWithVerifiedBuilds download visible evidence) = true ↔
      inspect download visible = .absent ∧ uploadLayoutValid download.entries = true ∧
      ∀ platform ∈ ([0, 1, 2] : List Nat), evidence platform = .valid := by
  have pass : verifiedBuilds evidence = true ↔
      ∀ platform ∈ ([0, 1, 2] : List Nat), evidence platform = .valid := by
    simp [verifiedBuilds]
  rw [← pass, ← and_assoc, ← guarded_upload_requires_absence_and_exact_layout]
  cases status : inspectWithUploadLayoutCheck download visible <;>
    cases builds : verifiedBuilds evidence <;>
    simp [inspectWithVerifiedBuilds, status, builds, uploadEligible]

theorem reuse_preserves_index_verification_regardless_of_local_proofs (download : Download)
    (evidence : Nat → BuildEvidence) :
    inspectWithVerifiedBuilds download true evidence = inspect download true := by
  rw [inspectWithVerifiedBuilds, guard_preserves_existing_release_inspection]
  by_cases available : download.status = .downloaded <;>
    by_cases count : wheelCount download.entries = 3 <;> simp [inspect, available, count]

theorem digest_mismatch_blocks_inspection_after_extraction (layout : Layout) (visible : Bool) :
    (receive .mismatches layout).entries = entries layout ∧
      (receive .mismatches layout).reportsOutput = false ∧
      inspect (receive .mismatches layout) visible = .blocked := by
  simp [receive, receiveEntries, inspect]

theorem valid_archive_digest_does_not_establish_wheel_completeness :
    wheelCount (receive .matches .missingWheel).entries = 2 ∧
      uploadEligible (inspect (receive .matches .missingWheel) false) = true ∧
      inspect (receive .matches .missingWheel) true = .stagedWheelCount := by decide

theorem raw_archive_hash_is_independent_of_local_attestation_presence :
    (receive .matches .missingAttestation).reportsOutput = true ∧
      Entry.attestation 2 ∉ (receive .matches .missingAttestation).entries ∧
      inspect (receive .matches .missingAttestation) true = .verified := by decide

inductive SourceChange | stable | missingBeforeSpecification (file : Entry) | missingDuringZip (file : Entry)
  deriving DecidableEq, Repr

inductive UploadStatus | archived | noFiles | sourceMissing
  deriving DecidableEq, Repr

inductive UploadCall | create | write | finalize
  deriving DecidableEq, Repr

structure Upload where
  status : UploadStatus
  archive : Option (List Entry) := none
  calls : List UploadCall := []
  warned : Bool := false
  deriving DecidableEq, Repr

/-- The input list is the glob's visible regular files. A disappearance before
    it is observed changes that list. Once selected, a disappearance at the SDK
    specification is an error, but an ENOENT warning during ZIP creation is not. -/
def produce (selected : List Entry) (change : SourceChange) : Upload :=
  if selected.isEmpty then { status := .noFiles }
  else
    let sealed := fun files warning => Upload.mk .archived (some files) [.create, .write, .finalize] warning
    match change with
    | .stable => sealed selected false
    | .missingBeforeSpecification file =>
      if file ∈ selected then { status := .sourceMissing } else sealed selected false
    | .missingDuringZip file => sealed (selected.filter (· != file)) (selected.contains file)

def inspectUploaded (uploaded : Upload) (visible : Bool) : Inspection :=
  match uploaded.archive with
  | none => .blocked
  | some files => inspectWithVerifiedBuilds (receiveEntries .matches files) visible (fun _ => .valid)

theorem selected_file_missing_at_specification_blocks_upload (selected : List Entry) (file : Entry)
    (member : file ∈ selected) :
    produce selected (.missingBeforeSpecification file) = { status := .sourceMissing } := by
  cases selected with
  | nil => simp at member
  | cons first rest => simp [produce, member]

theorem losing_a_wheel_during_zip_can_finalize_an_incomplete_archive :
    let upload := produce (entries .complete) (.missingDuringZip (.wheel 2))
    upload.archive = some (entries .missingWheel) ∧ upload.warned = true ∧
      inspectUploaded upload false = .invalidUploadLayout ∧
      inspectUploaded upload true = .stagedWheelCount := by decide

namespace Identity

structure Artifact where
  id : Nat
  name : String
  deriving DecidableEq, Repr

inductive Selection | missingReceipt | unavailable | selected (id : Nat)
  deriving DecidableEq, Repr

def download (receipt : Option Nat) (catalog : List Artifact) : Selection :=
  match receipt with
  | none => .missingReceipt
  | some id =>
    if catalog.any (fun asset => asset.id == id) then .selected id else .unavailable

def downloadByName (name : String) (catalog : List Artifact) : Selection :=
  match catalog.find? (fun asset => asset.name == name) with
  | none => .unavailable
  | some asset => .selected asset.id

theorem returned_id_is_the_producer_receipt (receipt : Option Nat)
    (catalog : List Artifact) (id : Nat) (selected : download receipt catalog = .selected id) :
    receipt = some id := by
  cases receipt with
  | none => simp [download] at selected
  | some produced =>
    by_cases present : catalog.any (fun asset => asset.id == produced) <;>
      simp_all [download]

theorem two_successful_reads_use_one_artifact (receipt : Option Nat)
    (before after : List Artifact) (first second : Nat)
    (inspected : download receipt before = .selected first)
    (published : download receipt after = .selected second) : first = second := by
  have a := returned_id_is_the_producer_receipt receipt before first inspected
  have b := returned_id_is_the_producer_receipt receipt after second published
  exact Option.some.inj (a.symm.trans b)

def archiveName := "pypi-wheels-run-attempt-commit"
def prepared : Artifact := ⟨41, archiveName⟩
def replacement : Artifact := ⟨42, archiveName⟩
def unrelated : Artifact := ⟨43, "other-attempt"⟩

theorem same_name_replacement_is_not_a_matching_receipt :
    download (some prepared.id) [replacement] = .unavailable ∧
      downloadByName prepared.name [replacement] = .selected replacement.id := by decide

end Identity

namespace ArchiveReceipt

-- Symbolic SHA-256 identities of the byte streams used in the replay.
inductive Bytes | prepared | different | invalidZip
  deriving DecidableEq, Repr

inductive Entry | file (content : Bytes) | symlink
  deriving DecidableEq, Repr

def admit (receipt : Option Bytes) (downloaded : List Entry) : Option Bytes :=
  match downloaded with
  | [.file content] =>
    if receipt = some content ∧ content ≠ .invalidZip then some content else none
  | _ => none

theorem admitted_archive_matches_receipt (receipt : Option Bytes) (downloaded : List Entry)
    (content : Bytes) (accepted : admit receipt downloaded = some content) :
    receipt = some content ∧ downloaded = [.file content] ∧ content ≠ .invalidZip := by
  cases downloaded with
  | nil => simp [admit] at accepted
  | cons entry entries =>
    cases entries with
    | cons first rest => cases entry <;> simp [admit] at accepted
    | nil =>
      cases entry with
      | symlink => simp [admit] at accepted
      | file value =>
        by_cases valid : receipt = some value ∧ value ≠ .invalidZip
        · simp [admit, valid] at accepted
          subst content
          exact ⟨valid.1, rfl, valid.2⟩
        · simp [admit, valid] at accepted

theorem inspection_and_publication_reveal_same_bytes (receipt : Option Bytes)
    (before after : List Entry) (first second : Bytes)
    (inspection : admit receipt before = some first)
    (publication : admit receipt after = some second) : first = second :=
  Option.some.inj (
    (admitted_archive_matches_receipt receipt before first inspection).1.symm.trans
      (admitted_archive_matches_receipt receipt after second publication).1)

theorem missing_catalogue_digest_does_not_override_producer_receipt :
    (receive .missing .complete).status = .downloaded ∧
      admit (some .prepared) [.file .different] = none := by decide

end ArchiveReceipt

end ReleaseOracle.PyPIArtifactHandoff
