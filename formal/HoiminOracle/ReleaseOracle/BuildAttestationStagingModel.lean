import Std.Data.String.ToNat

/- A flat, private staging directory contains the authenticated wheel and
attestation pairs. The output name is checked before staging and claimed again
with an exclusive directory creation. Successful bytes, copies, and preparation
are separate observations. -/
namespace ReleaseOracle.BuildAttestationStaging

inductive Contents | absent | prefix | complete
  deriving DecidableEq, Repr

inductive Transfer
  | copied
  | failedBeforeWrite
  | failedWithPrefix
  | failedAfterBytes
  deriving DecidableEq, Repr

def Transfer.contents : Transfer → Contents
  | .copied | .failedAfterBytes => .complete
  | .failedBeforeWrite => .absent
  | .failedWithPrefix => .prefix

inductive Claim | created | occupied | denied
  deriving DecidableEq, Repr

inductive Output
  | absent
  | foreign
  | owned (entries : List Contents)
  deriving DecidableEq, Repr

inductive StageResult
  | alreadyExists
  | validationFailed
  | claimFailed
  | copyFailed
  | discardFailed
  | cleanupFailed
  | staged
  deriving DecidableEq, Repr

structure Attempt where
  occupiedAtCheck : Bool
  verified : Bool
  /-- When verification fails, `occupied` describes a contender that appeared
  after preflight and before the failure. The other values mean no contender. -/
  claim : Claim
  transfers : List Transfer
  draftVerified : Bool
  cleanupOK : Bool
  discardOK : Bool := true

structure Observation where
  result : StageResult
  output : Output
  deriving DecidableEq, Repr

private def copiedAll (expected : Nat) (attempt : Attempt) : Prop :=
  attempt.transfers.length = expected ∧
    (∀ transfer ∈ attempt.transfers, transfer = .copied) ∧
    attempt.draftVerified = true

private instance (expected : Nat) (attempt : Attempt) : Decidable (copiedAll expected attempt) :=
  inferInstanceAs (Decidable (_ ∧ _ ∧ _))

/-- An ordinary per-entry error leaves the loop able to visit siblings.
Transfers record the outcome for each visited entry, including any bytes it
left behind. A shorter list represents an interruption before the full scan. -/
private def copyVerified (expected : Nat) (attempt : Attempt) : Observation :=
  if !attempt.verified then
    ⟨.validationFailed, if attempt.claim = .occupied then .foreign else .absent⟩
  else match attempt.claim with
    | .occupied => ⟨.claimFailed, .foreign⟩
    | .denied => ⟨.claimFailed, .absent⟩
    | .created =>
      let output := Output.owned (attempt.transfers.map Transfer.contents)
      if copiedAll expected attempt then ⟨.staged, output⟩
      else if attempt.discardOK then ⟨.copyFailed, .absent⟩
      else ⟨.discardFailed, output⟩

def stage (expected : Nat) (attempt : Attempt) : Observation :=
  if attempt.occupiedAtCheck then ⟨.alreadyExists, .foreign⟩
  else
    let observation := copyVerified expected attempt
    if attempt.cleanupOK then observation else { observation with result := .cleanupFailed }

/-- Failure to discard a private copy leaves the public path unchanged. -/
def stageAtomically (expected : Nat) (attempt : Attempt) : Observation :=
  let observed := stage expected attempt
  { observed with output := (stage expected { attempt with discardOK := true }).output }

theorem atomic_copy_failure_does_not_occupy_output (expected : Nat) (attempt : Attempt)
    (vacant : attempt.occupiedAtCheck = false) (verified : attempt.verified = true)
    (claimed : attempt.claim = .created) (copyError : ¬ copiedAll expected attempt) :
    (stageAtomically expected attempt).output = .absent := by
  cases cleanup : attempt.cleanupOK <;>
    simp_all [stageAtomically, stage, copyVerified, copiedAll]
  all_goals
    split
    · rename_i completeCopy
      obtain ⟨count, transfers, attributes⟩ := completeCopy
      have impossible := copyError count transfers
      simp [attributes] at impossible
    · rfl

inductive UploadReply | acknowledged | refused | storedWithoutReply
  deriving DecidableEq, Repr

inductive Preparation | blocked | nameConflict | uploadFailed | storedWithoutSuccess | ready
  deriving DecidableEq, Repr

/-- The artifact step follows both the staging command and publication of its
workflow outputs. A server-side artifact does not supply a job success receipt. -/
def prepare (staged : Observation) (outputsOK : Bool) (reply : UploadReply)
    (nameOccupied : Bool := false) : Preparation :=
  if staged.result = .staged ∧ outputsOK then
    if nameOccupied then .nameConflict
    else match reply with
      | .acknowledged => .ready
      | .refused => .uploadFailed
      | .storedWithoutReply => .storedWithoutSuccess
  else .blocked

structure OutputReceipt where
  appendAttempted : Bool
  retained : String
  success : Bool
  deriving DecidableEq, Repr

/-- Workflow outputs are ASCII lines appended after staging returns success.
    A capacity-limited append retains its exact prefix, including an incomplete line.
    `initialBytes` accounts for a successful first append that crosses the file limit. -/
def appendOutputs (staged : Observation) (payload : String) (openOK : Bool)
    (remaining : Option Nat) (initialBytes : Nat := 0) : OutputReceipt :=
  if staged.result != .staged then ⟨false, "", false⟩
  else if !openOK then ⟨true, "", false⟩
  else
    let chars := payload.toList
    let limit := max (remaining.getD chars.length) initialBytes
    ⟨true, String.ofList (chars.take limit), chars.length ≤ limit⟩

theorem successful_output_append_is_complete (staged : Observation) (payload : String)
    (openOK : Bool) (remaining : Option Nat) (initialBytes : Nat)
    (success : (appendOutputs staged payload openOK remaining initialBytes).success = true) :
    staged.result = .staged ∧ (appendOutputs staged payload openOK remaining initialBytes).retained = payload := by
  by_cases stageOK : staged.result = .staged <;> cases openOK <;> simp [appendOutputs, stageOK] at success ⊢
  rw [List.take_of_length_le success]
  simp

theorem incomplete_output_append_blocks_upload (staged : Observation) (payload : String)
    (openOK : Bool) (remaining : Option Nat) (initialBytes : Nat) (reply : UploadReply)
    (incomplete : (appendOutputs staged payload openOK remaining initialBytes).retained ≠ payload) :
    prepare staged (appendOutputs staged payload openOK remaining initialBytes).success reply = .blocked := by
  by_cases success : (appendOutputs staged payload openOK remaining initialBytes).success = true
  · exact False.elim (incomplete (successful_output_append_is_complete _ _ _ _ _ success).2)
  · simp [prepare, success]

structure ArtifactName where
  runId : Nat
  attempt : Nat
  commit : String
  deriving DecidableEq, Repr

def ArtifactName.render (name : ArtifactName) : String :=
  (s!"pypi-wheels-{name.runId}-" ++ name.attempt.repr) ++ ("-" ++ name.commit)

theorem artifact_attempt_injective (runId first second : Nat) (commit : String) :
    (ArtifactName.mk runId first commit).render = (ArtifactName.mk runId second commit).render ↔
      first = second := by
  simp [ArtifactName.render, Nat.repr_inj]

/-- The new upload conflicts with an earlier retained artifact only when
    it uses the same run, attempt and commit. -/
def retry (previousName nextName : ArtifactName) (previouslyOccupied : Bool)
    (previous : Preparation) (staged : Observation)
    (outputsOK : Bool) (reply : UploadReply) : Preparation :=
  let retained := previouslyOccupied || previous == .storedWithoutSuccess || previous == .ready
  prepare staged outputsOK reply ((previousName.render == nextName.render) && retained)

theorem existing_output_preserved (expected : Nat) (attempt : Attempt)
    (occupied : attempt.occupiedAtCheck = true) :
    stage expected attempt = ⟨.alreadyExists, .foreign⟩ := by
  simp [stage, occupied]

theorem late_output_claim_preserved (expected : Nat) (attempt : Attempt)
    (available : attempt.occupiedAtCheck = false) (collision : attempt.claim = .occupied) :
    (stage expected attempt).output = .foreign := by
  cases cleanup : attempt.cleanupOK <;> cases verified : attempt.verified <;>
    simp [stage, copyVerified, available, verified, collision, cleanup]

theorem reported_copy_failure_does_not_occupy_output (expected : Nat) (attempt : Attempt)
    (failed : (stage expected attempt).result = .copyFailed) :
    (stage expected attempt).output = .absent := by
  by_cases occupied : attempt.occupiedAtCheck <;> simp [stage, occupied] at failed ⊢
  cases cleanup : attempt.cleanupOK <;> simp [cleanup] at failed ⊢
  by_cases verified : attempt.verified <;> cases claim : attempt.claim <;>
    simp [copyVerified, verified, claim] at failed ⊢
  by_cases complete : copiedAll expected attempt <;> cases discard : attempt.discardOK <;>
    simp_all

theorem staged_requires_verified_complete_output (expected : Nat) (attempt : Attempt)
    (success : (stage expected attempt).result = .staged) :
    attempt.verified = true ∧ attempt.draftVerified = true ∧ attempt.cleanupOK = true ∧
      ∃ entries, (stage expected attempt).output = .owned entries ∧
        entries.length = expected ∧ ∀ entry ∈ entries, entry = .complete := by
  by_cases occupied : attempt.occupiedAtCheck
  · simp [stage, occupied] at success
  have cleanup : attempt.cleanupOK = true := by
    by_cases succeeded : attempt.cleanupOK
    · exact succeeded
    · simp [stage, occupied, succeeded] at success
  by_cases verified : attempt.verified
  · cases claim : attempt.claim
    case created =>
      by_cases copied : copiedAll expected attempt
      · have ⟨length, allCopied, checked⟩ := copied
        refine ⟨verified, checked, cleanup, attempt.transfers.map Transfer.contents, ?_, ?_, ?_⟩
        · simp [stage, copyVerified, occupied, verified, claim, copied, cleanup]
        · simpa using length
        · intro entry present
          obtain ⟨transfer, member, rfl⟩ := List.mem_map.mp present
          rw [allCopied transfer member]
          rfl
      · cases discard : attempt.discardOK <;>
          simp [stage, copyVerified, occupied, verified, claim, copied, cleanup, discard] at success
    case occupied => simp [stage, copyVerified, occupied, verified, claim, cleanup] at success
    case denied => simp [stage, copyVerified, occupied, verified, claim, cleanup] at success
  · simp [stage, copyVerified, occupied, verified, cleanup] at success

theorem ready_requires_stage_success_and_output_receipt (staged : Observation)
    (outputsOK : Bool) (reply : UploadReply) (ready : prepare staged outputsOK reply = .ready) :
    staged.result = .staged ∧ outputsOK = true ∧ reply = .acknowledged := by
  unfold prepare at ready
  split at ready
  · rename_i allowed
    cases reply <;> simp_all
  · contradiction

theorem stage_error_blocks_artifact (observation : Observation)
    (failed : observation.result ≠ .staged) (outputsOK : Bool) (reply : UploadReply)
    (occupied : Bool) : prepare observation outputsOK reply occupied = .blocked := by
  simp [prepare, failed]

theorem same_attempt_conflicts_after_lost_reply (staged : Observation) (name : ArtifactName)
    (success : staged.result = .staged) (reply : UploadReply) :
    retry name name false (prepare staged true .storedWithoutReply) staged true reply = .nameConflict := by
  simp [retry, prepare, success]

theorem fresh_attempt_can_acknowledge_after_lost_reply (staged : Observation) (name : ArtifactName)
    (success : staged.result = .staged) :
    retry name { name with attempt := name.attempt + 1 } false
      (prepare staged true .storedWithoutReply) staged true .acknowledged = .ready := by
  have different : name.render ≠ { name with attempt := name.attempt + 1 }.render := by
    intro equal
    have attempt := (artifact_attempt_injective name.runId name.attempt (name.attempt + 1) name.commit).mp equal
    simp at attempt
  simp [retry, prepare, success, different]

inductive FileEntry | vacant | regular | fifo | linked
  deriving DecidableEq, Repr

inductive FileOperation | read | create | applyAttributes | inspectDraft
  deriving DecidableEq, Repr

inductive FileAccess | advance | refuse | wait | overwrite
  deriving DecidableEq, Repr

structure FilePolicy where
  nonblockingRead : Bool := true
  exclusiveCreate : Bool := true
  singleLinkDraft : Bool := true
  attributesByDescriptor : Bool := true

def guardedFiles : FilePolicy := {}

def fileAccess (policy : FilePolicy) : FileOperation → FileEntry → FileAccess
  | .read, .regular | .read, .linked => .advance
  | .read, .fifo => if policy.nonblockingRead then .refuse else .wait
  | .read, .vacant => .refuse
  | .create, .vacant => .advance
  | .create, .linked => if policy.exclusiveCreate then .refuse else .overwrite
  | .create, .fifo => if policy.exclusiveCreate then .refuse else .wait
  | .create, .regular => if policy.exclusiveCreate then .refuse else .advance
  | .applyAttributes, .linked => if policy.attributesByDescriptor then .advance else .overwrite
  | .applyAttributes, _ => .advance
  | .inspectDraft, .regular => .advance
  | .inspectDraft, .linked => if policy.singleLinkDraft then .refuse else .advance
  | .inspectDraft, .vacant | .inspectDraft, .fifo => .refuse

structure FileCheckpoint where
  operation : FileOperation
  entry : FileEntry
  /-- The occupied entry is in the outer draft on the publication filesystem. -/
  outerDraft : Bool := false

structure FileObservation where
  accepted : Bool := false
  published : Bool
  stageRetained : Bool := false
  waiting : Bool := false
  peerChanged : Bool := false
  deriving DecidableEq, Repr

def foreignDraftEntry (checkpoint : FileCheckpoint) : Bool :=
  checkpoint.outerDraft && (checkpoint.entry == .fifo || checkpoint.entry == .linked)

/-- The caller reaches publication or upload eligibility after the access
    sequence and the existing digest, layout and signature checks. A refusal
    leaves a foreign draft entry in place for explicit recovery. -/
def observeFiles (policy : FilePolicy) (verificationOnly verified : Bool)
    (checks : List FileCheckpoint) : FileObservation :=
  match checks with
  | [] => { accepted := verified, published := verificationOnly || verified }
  | check :: rest =>
    match fileAccess policy check.operation check.entry with
    | .advance => observeFiles policy verificationOnly verified rest
    | .refuse => { published := verificationOnly, stageRetained := foreignDraftEntry check }
    | .wait => { published := verificationOnly, waiting := true }
    | .overwrite => { observeFiles policy verificationOnly verified rest with peerChanged := true }

theorem guarded_read_rejects_fifo : fileAccess guardedFiles .read .fifo = .refuse := rfl

theorem guarded_create_requires_vacancy (entry : FileEntry) :
    fileAccess guardedFiles .create entry = .advance ↔ entry = .vacant := by
  cases entry <;> decide

theorem linked_draft_is_retained (remaining : List FileCheckpoint) (verified : Bool) :
    observeFiles guardedFiles false verified (⟨.inspectDraft, .linked, true⟩ :: remaining) =
      { published := false, stageRetained := true } := rfl

theorem relinking_before_attributes_preserves_peer (remaining : List FileCheckpoint)
    (verified : Bool) :
    observeFiles guardedFiles false verified
      (⟨.applyAttributes, .linked, true⟩ :: ⟨.inspectDraft, .linked, true⟩ :: remaining) =
      { published := false, stageRetained := true } := rfl

def retryFiles (observation : FileObservation) (removedForeignEntry : Bool)
    (checks : List FileCheckpoint) (verified : Bool) : FileObservation :=
  if observation.stageRetained && !removedForeignEntry then observation
  else observeFiles guardedFiles false verified checks

theorem foreign_draft_blocks_retry (observation : FileObservation)
    (retained : observation.stageRetained = true) (checks : List FileCheckpoint)
    (verified : Bool) : retryFiles observation false checks verified = observation := by
  simp [retryFiles, retained]

theorem guarded_files_preserve_peer_and_publication (checks : List FileCheckpoint)
    (verificationOnly verified : Bool) :
    let observed := observeFiles guardedFiles verificationOnly verified checks
    observed.waiting = false ∧ observed.peerChanged = false ∧
      observed.published = (verificationOnly || observed.accepted) ∧
      (observed.accepted = true → verified = true) := by
  induction checks with
  | nil => simp [observeFiles]
  | cons checkpoint rest ih =>
    cases checkpoint with
    | mk operation entry outerDraft =>
      cases operation <;> cases entry <;> simp_all [observeFiles, fileAccess, guardedFiles]
      all_goals exact ih.2.2.2

end ReleaseOracle.BuildAttestationStaging
