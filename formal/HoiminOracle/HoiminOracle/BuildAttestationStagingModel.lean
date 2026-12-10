/- A flat, private staging directory contains the authenticated wheel and
attestation pairs. The output name is checked before staging and claimed again
with an exclusive directory creation. Successful bytes, copies, and preparation
are separate observations. -/
namespace HoiminOracle.BuildAttestationStaging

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
  directoryAttributesOK : Bool
  cleanupOK : Bool
  discardOK : Bool := true

structure Observation where
  result : StageResult
  output : Output
  deriving DecidableEq, Repr

private def copiedAll (expected : Nat) (attempt : Attempt) : Prop :=
  attempt.transfers.length = expected ∧
    (∀ transfer ∈ attempt.transfers, transfer = .copied) ∧
    attempt.directoryAttributesOK = true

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

/-- A rerun uses a fresh workspace and the previous run's artifact name.
A separate dispatch uses a new run ID. The previous artifact is still retained. -/
def retry (sameRun previouslyOccupied : Bool) (previous : Preparation) (staged : Observation)
    (outputsOK : Bool) (reply : UploadReply) : Preparation :=
  let retained := previouslyOccupied || previous == .storedWithoutSuccess || previous == .ready
  prepare staged outputsOK reply (sameRun && retained)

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
    attempt.verified = true ∧ attempt.cleanupOK = true ∧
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
      · have ⟨length, allCopied, _⟩ := copied
        refine ⟨verified, cleanup, attempt.transfers.map Transfer.contents, ?_, ?_, ?_⟩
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

theorem same_run_conflicts_after_lost_reply (staged : Observation)
    (success : staged.result = .staged) (reply : UploadReply) :
    retry true false (prepare staged true .storedWithoutReply) staged true reply = .nameConflict := by
  simp [retry, prepare, success]

theorem fresh_run_can_acknowledge_after_lost_reply (staged : Observation)
    (success : staged.result = .staged) :
    retry false false (prepare staged true .storedWithoutReply) staged true .acknowledged = .ready := by
  simp [retry, prepare, success]

end HoiminOracle.BuildAttestationStaging
