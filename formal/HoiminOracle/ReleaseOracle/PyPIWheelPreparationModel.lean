import ReleaseOracle.ReleaseWheelStageModel
import ReleaseOracle.WheelValidationModel

namespace ReleaseOracle.PyPIWheelPreparation

open ReleaseWheelStage (CopyIssue File Files Stage Wheel)

/-- macOS, manylinux, and Windows are the sorted stable wheel filenames. -/
def inventory : List Wheel := [.alpha, .beta, .gamma]

inductive Output
  | absent
  | foreign
  | owned (files : Files)

inductive Result
  | validationFailed (reason : WheelValidation.BatchOutcome)
  | outputExists | createFailed | copyFailed (wheel : Wheel) (issue : CopyIssue)
  | copyDigestFailed | prepared
  deriving DecidableEq, Repr

structure Observation where
  result : Result
  output : Output
  claimAttempted : Bool := false
  copies : List Wheel := []

def empty : Files := fun _ => .absent

abbrev Bundle := List (String × List UInt8)

inductive PublicationCut | beforeMarker | duringCopy | beforePublish | afterPublish | duringDiscard
  deriving DecidableEq, Repr

inductive DraftStage | absent | empty | markerOnly | payload | foreign
  deriving DecidableEq, Repr

structure RecoveryState where
  leased : Bool
  draft : DraftStage
  output : Option Bundle
  deriving DecidableEq, Repr

def stageAtExit : PublicationCut → DraftStage
  | .beforeMarker => .empty
  | .afterPublish => .markerOnly
  | _ => .payload

def acquireStage (state : RecoveryState) : Option RecoveryState :=
  if state.leased then none else some { state with leased := true }

/-- Keep the marker until all payload files are gone, then remove the empty
    reserved directory. Each intermediate stage can be inspected after exit. -/
def discardStep : DraftStage → Option DraftStage
  | .payload => some .markerOnly
  | .markerOnly => some .empty
  | .empty | .absent => some .absent
  | .foreign => none

def reclaimStage (state : RecoveryState) : Option RecoveryState :=
  if !state.leased || state.draft == .foreign then none
  else some { state with draft := .absent }

theorem live_lease_prevents_recovery_claim (state : RecoveryState)
    (live : state.leased = true) : acquireStage state = none := by
  simp [acquireStage, live]

theorem unowned_stage_refuses_reclamation (state : RecoveryState)
    (foreign : state.draft = .foreign) : reclaimStage state = none := by
  simp [reclaimStage, foreign]

theorem interrupted_discard_remains_reclaimable (stage next : DraftStage)
    (step : discardStep stage = some next) : next ≠ .foreign := by
  cases stage <;> simp [discardStep] at step
  all_goals subst next; decide

theorem retry_reclaims_stage_at_every_exit (cut : PublicationCut) (output : Option Bundle) :
    (acquireStage ⟨false, stageAtExit cut, output⟩).bind reclaimStage =
      some ⟨true, .absent, output⟩ := by
  cases cut <;> simp [acquireStage, reclaimStage, stageAtExit]

/-- Only a checked complete bundle can occupy a vacant public path. A
    preexisting directory, including an empty one, is represented by `some`. -/
def publishDirectory (approved copied : Bundle) (prior : Option Bundle) : Option Bundle :=
  if copied = approved then prior.or (some approved) else prior

def afterProcessExit (cut : PublicationCut) (approved copied : Bundle) (prior : Option Bundle) :
    Option Bundle :=
  if cut = .afterPublish then publishDirectory approved copied prior else prior

theorem occupied_public_path_is_preserved (approved copied prior : Bundle) :
    publishDirectory approved copied (some prior) = some prior := by
  simp [publishDirectory]

theorem mismatched_bundle_is_never_published (approved copied : Bundle) (prior : Option Bundle)
    (differs : copied ≠ approved) : publishDirectory approved copied prior = prior := by
  simp [publishDirectory, differs]

inductive DirectoryIdentity | approved | otherDirectory | directoryLink
  deriving DecidableEq, Repr

structure IdentityObservation where
  output : Option DirectoryIdentity
  retained : Bool
  accepted : Bool
  deriving DecidableEq, Repr

/-- The receipt names the prepared directory. The exclusive rename observes
    the destination independently of the source check. Readback can see a
    different entry, in which case the caller reports failure and preserves
    the object it found at the destination. -/
def publishWithIdentity (prior : Option DirectoryIdentity) (sourceAtCheck outputAtReadback : DirectoryIdentity)
    (checkSource checkReceipt : Bool := true) : IdentityObservation :=
  if checkSource && sourceAtCheck != .approved then ⟨prior, true, false⟩
  else match prior with
    | some entry => ⟨some entry, sourceAtCheck != .approved, false⟩
    | none => ⟨some outputAtReadback, false, !checkReceipt || outputAtReadback == .approved⟩

def needsExternalRepair (observed : IdentityObservation) : Bool :=
  observed.retained || observed.output.isSome

theorem identity_success_requires_approved_directory
    (prior : Option DirectoryIdentity) (sourceAtCheck outputAtReadback : DirectoryIdentity)
    (accepted : (publishWithIdentity prior sourceAtCheck outputAtReadback).accepted = true) :
    prior = none ∧ sourceAtCheck = .approved ∧ outputAtReadback = .approved := by
  cases prior <;> cases sourceAtCheck <;> cases outputAtReadback <;>
    simp_all [publishWithIdentity]

theorem initial_replacement_is_retained (prior : Option DirectoryIdentity)
    (replacement outputAtReadback : DirectoryIdentity) (changed : replacement ≠ .approved) :
    publishWithIdentity prior replacement outputAtReadback = ⟨prior, true, false⟩ := by
  simp [publishWithIdentity, changed]

theorem readback_replacement_is_preserved_but_refused (replacement : DirectoryIdentity)
    (changed : replacement ≠ .approved) :
    publishWithIdentity none .approved replacement = ⟨some replacement, false, false⟩ ∧
      needsExternalRepair (publishWithIdentity none .approved replacement) = true := by
  simp [publishWithIdentity, needsExternalRepair, changed]

def createDraftChild (opened visible : DirectoryIdentity) (relative : Bool := true) :
    Option DirectoryIdentity :=
  if opened != .approved then none else some (if relative then opened else visible)

theorem guarded_child_creation_uses_approved_directory (opened visible target : DirectoryIdentity)
    (created : createDraftChild opened visible = some target) : target = .approved := by
  cases opened <;> simp_all [createDraftChild]

def claimedDraftTarget (opened recorded : DirectoryIdentity) (useClaim := true) :
    Option DirectoryIdentity :=
  if opened == (if useClaim then .approved else recorded) then some opened else none

theorem using_the_claim_only_targets_the_approved_draft
    (opened recorded target : DirectoryIdentity)
    (targeted : claimedDraftTarget opened recorded = some target) : target = .approved := by
  cases opened <;> simp_all [claimedDraftTarget]

def confirmPublishedBytes (observed : IdentityObservation) (bytesMatch : Bool)
    (verify : Bool := true) : IdentityObservation :=
  { observed with accepted := observed.accepted && (!verify || bytesMatch) }

theorem published_success_requires_matching_bytes (observed : IdentityObservation) (bytesMatch : Bool)
    (accepted : (confirmPublishedBytes observed bytesMatch).accepted = true) :
    observed.accepted = true ∧ bytesMatch = true := by
  simpa [confirmPublishedBytes] using accepted

theorem readback_mismatch_preserves_public_path (observed : IdentityObservation) :
    (confirmPublishedBytes observed false).output = observed.output ∧
      (confirmPublishedBytes observed false).accepted = false := by
  simp [confirmPublishedBytes]

structure FileVersion where
  object : Nat
  change : Nat
  deriving DecidableEq, Repr

structure PublishedReadback where
  initial : FileVersion
  opened : FileVersion
  hashed : FileVersion
  final : FileVersion
  digestMatches : Bool
  deriving DecidableEq, Repr

def PublishedReadback.stable (file : PublishedReadback) : Bool :=
  file.opened == file.initial && file.hashed == file.initial && file.final == file.initial

def confirmReadback (observed : IdentityObservation) (files : List PublishedReadback)
    (checkVersions : Bool := true) : IdentityObservation :=
  confirmPublishedBytes observed
    (files.all fun file => file.digestMatches && (!checkVersions || file.stable))

theorem successful_readback_checks_all_files (observed : IdentityObservation)
    (files : List PublishedReadback) (accepted : (confirmReadback observed files).accepted = true)
    (file : PublishedReadback) (present : file ∈ files) :
    file.digestMatches = true ∧ file.opened = file.initial ∧
      file.hashed = file.initial ∧ file.final = file.initial := by
  have valid := (published_success_requires_matching_bytes _ _ accepted).2
  have checked := (List.all_eq_true.mp valid) file present
  simpa [PublishedReadback.stable, and_assoc] using checked

theorem readback_leaves_output_in_place (observed : IdentityObservation)
    (files : List PublishedReadback) :
    (confirmReadback observed files).output = observed.output := rfl

def confirmDirectoryReadback (opened atInventory : DirectoryIdentity)
    (approvedBytesMatch replacementBytesMatch : Bool) (bindDirectory := true) : Bool :=
  let observed := if bindDirectory then opened else atInventory
  (!bindDirectory || opened == .approved) &&
    (if observed == .approved then approvedBytesMatch else replacementBytesMatch)

theorem accepted_directory_readback_checks_the_approved_bytes
    (opened atInventory : DirectoryIdentity) (approvedBytesMatch replacementBytesMatch : Bool)
    (accepted : confirmDirectoryReadback opened atInventory approvedBytesMatch replacementBytesMatch = true) :
    opened = .approved ∧ approvedBytesMatch = true := by
  cases opened <;> simp_all [confirmDirectoryReadback]

inductive WheelRead
  | releaseJson | manifest | wheelDigest | project | wheelMetadata | license
  | copySource | draftDigest | draftMetadata
  deriving DecidableEq, Repr

def WheelRead.beforeClaim : WheelRead → Bool
  | .copySource | .draftDigest | .draftMetadata => false
  | _ => true

def WheelRead.inDraft : WheelRead → Bool
  | .draftDigest | .draftMetadata => true
  | _ => false

inductive WheelOpenFault
  | fifo (atRead : WheelRead) | occupiedDraft | extraDraft | linkedReadback
  deriving DecidableEq, Repr

inductive WheelOpenOutcome
  | nonRegular | foreignStage | outputExists | copyMismatch | inventoryMismatch | prepared | waitingForWriter
  deriving DecidableEq, Repr

structure WheelOpenObservation where
  outcome : WheelOpenOutcome
  published : Option Bundle
  stage : DraftStage
  peerChanged : Bool := false
  deriving DecidableEq, Repr

/-- A FIFO planted in the draft or a linked occupant is foreign to cleanup.
    A FIFO outside the stage does not prevent cleanup of owned drafts. -/
def prepareWithFileAccess (fault : Option WheelOpenFault) (approved copied : Bundle)
    (prior : Option Bundle) (stage : DraftStage) (nonblocking := true) (exclusive := true)
    (inspectDraft := true) :
    WheelOpenObservation :=
  let publish (peerChanged : Bool) : WheelOpenObservation :=
    if copied = approved then
      if inspectDraft && fault == some .extraDraft then
        ⟨.inventoryMismatch, prior, .absent, peerChanged⟩
      else if inspectDraft && fault == some .linkedReadback then
        ⟨.foreignStage, prior, .foreign, peerChanged⟩
      else ⟨.prepared, publishDirectory approved copied prior, .absent, peerChanged⟩
    else ⟨.copyMismatch, prior, .absent, peerChanged⟩
  let early := fault.any fun event => match event with
    | .fifo atRead => atRead.beforeClaim
    | _ => false
  if early then
    ⟨if nonblocking then .nonRegular else .waitingForWriter, prior, stage, false⟩
  else if stage = .foreign then ⟨.foreignStage, prior, stage, false⟩
  else if prior.isSome then ⟨.outputExists, prior, .absent, false⟩
  else match fault with
  | none => publish false
  | some (.fifo atRead) =>
    if !nonblocking then ⟨.waitingForWriter, prior, .payload, false⟩
    else if atRead.inDraft then ⟨.foreignStage, prior, .foreign, false⟩
    else ⟨.nonRegular, prior, .absent, false⟩
  | some .occupiedDraft =>
    if exclusive then ⟨.foreignStage, prior, .foreign, false⟩ else publish true
  | some .extraDraft | some .linkedReadback => publish false

theorem guarded_preparation_does_not_wait_or_change_peer (fault : Option WheelOpenFault)
    (approved copied : Bundle) (prior : Option Bundle) (stage : DraftStage) :
    let result := prepareWithFileAccess fault approved copied prior stage
    result.outcome ≠ .waitingForWriter ∧ result.peerChanged = false := by
  rcases fault with _ | (atRead | _ | _ | _) <;> cases prior <;> cases stage
  all_goals try cases atRead
  all_goals
    simp [prepareWithFileAccess, WheelRead.beforeClaim, WheelRead.inDraft] <;> split <;> simp_all

theorem guarded_preparation_refusal_keeps_publication (fault : Option WheelOpenFault)
    (approved copied : Bundle) (prior : Option Bundle) (stage : DraftStage)
    (refused : (prepareWithFileAccess fault approved copied prior stage).outcome ≠ .prepared) :
    (prepareWithFileAccess fault approved copied prior stage).published = prior := by
  rcases fault with _ | (atRead | _ | _ | _) <;> cases prior <;> cases stage
  all_goals try cases atRead
  all_goals
    by_cases same : copied = approved <;>
      simp_all [prepareWithFileAccess, WheelRead.beforeClaim, WheelRead.inDraft]

theorem guarded_preparation_publishes_only_approved_bundle (fault : Option WheelOpenFault)
    (approved copied : Bundle) (prior : Option Bundle) (stage : DraftStage)
    (accepted : (prepareWithFileAccess fault approved copied prior stage).outcome = .prepared) :
    copied = approved ∧ (prepareWithFileAccess fault approved copied prior stage).published = some approved := by
  rcases fault with _ | (atRead | _ | _ | _) <;> cases prior <;> cases stage
  all_goals try cases atRead
  all_goals
    by_cases same : copied = approved <;>
      simp_all [prepareWithFileAccess, WheelRead.beforeClaim, WheelRead.inDraft, publishDirectory]

theorem retry_preserves_foreign_draft (approved copied : Bundle) (prior : Option Bundle) :
    prepareWithFileAccess none approved copied prior .foreign =
      ⟨.foreignStage, prior, .foreign, false⟩ := rfl

theorem process_exit_before_publication_allows_retry (cut : PublicationCut) (first copied retry : Bundle)
    (beforeCommit : cut ≠ .afterPublish) :
    publishDirectory retry retry (afterProcessExit cut first copied none) = some retry := by
  simp [publishDirectory, afterProcessExit, beforeCommit]

theorem process_exit_after_publication_preserves_complete_bundle (first retry : Bundle) :
    publishDirectory retry retry (afterProcessExit .afterPublish first first none) = some first := by
  simp [publishDirectory, afterProcessExit]

def prepare (validation : WheelValidation.BatchOutcome) (before : Output) (claimOK : Bool)
    (sources : Files) (failAfter : Wheel → Option Nat) : Observation :=
  if validation != .readyToStage then { result := .validationFailed validation, output := before }
  else match before with
  | .foreign | .owned _ => { result := .outputExists, output := before, claimAttempted := true }
  | .absent =>
    if !claimOK then { result := .createFailed, output := .absent, claimAttempted := true }
    else
      let copied := ReleaseWheelStage.stage sources failAfter inventory empty
      let result := match copied.issue with
        | none => Result.prepared
        | some (wheel, issue) => .copyFailed wheel issue
      ⟨result, .owned copied.files, true, copied.attempted⟩

/-- The post-copy check uses the approved snapshot rather than reading the
    source paths or manifest again. Byte identities represent digests here. -/
def passesCopyRecheck (approved : Files) (observed : Observation) : Bool :=
  match observed.result, observed.output with
  | .prepared, .owned copied => inventory.all fun wheel => copied wheel == approved wheel
  | _, _ => false

theorem accepted_recheck_binds_each_copied_wheel (approved copied : Files) (observed : Observation)
    (prepared : observed.result = .prepared) (owned : observed.output = .owned copied)
    (accepted : passesCopyRecheck approved observed = true) (wheel : Wheel) (listed : wheel ∈ inventory) :
    copied wheel = approved wheel := by
  simp [passesCopyRecheck, prepared, owned, List.all_eq_true] at accepted
  exact accepted wheel listed

def verifyPreparedCopy (approved : Files) (observed : Observation) : Observation :=
  if observed.result = .prepared ∧ passesCopyRecheck approved observed = false then
    { observed with result := .copyDigestFailed, output := .absent }
  else observed

/-- A reported transfer failure discards the newly claimed destination.
    Validation and claim failures leave any earlier owner alone. -/
def discardFailedTransfer (approved : Files) (observed : Observation) : Observation :=
  match observed.result with
  | .copyFailed .. => { observed with output := .absent }
  | _ => verifyPreparedCopy approved observed

theorem failed_transfer_leaves_destination_available (approved : Files) (observed : Observation)
    (wheel : Wheel) (issue : CopyIssue) (failed : observed.result = .copyFailed wheel issue) :
    (discardFailedTransfer approved observed).output = .absent := by
  simp [discardFailedTransfer, failed]

theorem retry_after_failed_transfer_repeats_with_fresh_output
    (approved : Files) (observed : Observation) (wheel : Wheel) (issue : CopyIssue)
    (failed : observed.result = .copyFailed wheel issue) (sources : Files) :
    (prepare .readyToStage (discardFailedTransfer approved observed).output true sources (fun _ => none)).copies =
      (prepare .readyToStage .absent true sources (fun _ => none)).copies := by
  rw [failed_transfer_leaves_destination_available _ _ _ _ failed]

theorem verified_preparation_binds_each_copied_wheel (approved copied : Files) (observed : Observation)
    (prepared : (verifyPreparedCopy approved observed).result = .prepared)
    (owned : (verifyPreparedCopy approved observed).output = .owned copied)
    (wheel : Wheel) (listed : wheel ∈ inventory) : copied wheel = approved wheel := by
  unfold verifyPreparedCopy at prepared owned
  split at prepared <;> rename_i checked
  · contradiction
  · simp [checked] at owned
    have accepted : passesCopyRecheck approved observed = true := by
      cases value : passesCopyRecheck approved observed <;> simp_all
    exact accepted_recheck_binds_each_copied_wheel approved copied observed prepared owned accepted wheel listed

theorem rejected_batch_never_claims_destination (validation : WheelValidation.BatchOutcome)
    (before : Output) (claimOK : Bool) (sources : Files) (failAfter : Wheel → Option Nat)
    (rejected : validation ≠ .readyToStage) :
    prepare validation before claimOK sources failAfter = { result := .validationFailed validation, output := before } := by
  cases validation <;> simp_all [prepare]

theorem prepared_requires_validated_wheels (policy : WheelValidation.Policy) (wheels : List (Bool × WheelValidation.Archive))
    (before : Output) (claimOK : Bool) (sources : Files) (failAfter : Wheel → Option Nat)
    (ready : (prepare (WheelValidation.validateBatch policy 0 wheels) before claimOK sources failAfter).result = .prepared) :
    ∀ wheel ∈ wheels, wheel.1 = true ∧ WheelValidation.validate policy wheel.2 = .accepted := by
  cases validation : WheelValidation.validateBatch policy 0 wheels with
  | badDigest | badWheel => simp [prepare, validation] at ready
  | readyToStage => exact WheelValidation.stage_ready_requires_each_digest_and_wheel policy 0 wheels validation

theorem copy_failure_claims_output_and_keeps_attempted_prefix (validation : WheelValidation.BatchOutcome)
    (before : Output) (claimOK : Bool) (sources : Files) (failAfter : Wheel → Option Nat) (wheel : Wheel) (error : CopyIssue)
    (failed : (prepare validation before claimOK sources failAfter).result = .copyFailed wheel error) :
    let recorded := prepare validation before claimOK sources failAfter
    ∃ files suffix, recorded.output = .owned files ∧ recorded.copies ++ suffix = inventory := by
  cases validation <;> cases before <;> cases claimOK <;> simp [prepare] at failed ⊢
  exact ReleaseWheelStage.attempts_form_prefix sources empty failAfter inventory

theorem same_directory_retry_preserves_claimed_files (previous : Observation) (files : Files) (sources : Files)
    (failAfter : Wheel → Option Nat) (claimed : previous.output = .owned files) :
    prepare .readyToStage previous.output true sources failAfter =
      { result := .outputExists, output := .owned files, claimAttempted := true } := by
  simp [claimed, prepare]

theorem prepared_output_uses_current_wheel_bytes (sources : Files) (failAfter : Wheel → Option Nat) (wheel : Wheel)
    (listed : wheel ∈ inventory) (success : (prepare .readyToStage .absent true sources failAfter).result = .prepared) :
    ∃ staged, (prepare .readyToStage .absent true sources failAfter).output = .owned staged ∧
      staged wheel = sources wheel := by
  let staged := ReleaseWheelStage.stage sources failAfter inventory empty
  have copied : staged.issue = none := by
    cases status : staged.issue <;> simp_all [staged, prepare]
  exact ⟨staged.files, rfl, ReleaseWheelStage.successful_stage_uses_current_source _ _ _ _ _ listed copied⟩

/-- A successful validation batch and a successful copy bind the staged bytes
    to the validated snapshot when the source bytes agree at both observations. -/
theorem prepared_output_matches_validated_snapshot (validated sources : Files) (failAfter : Wheel → Option Nat)
    (wheel : Wheel) (listed : wheel ∈ inventory) (stable : sources wheel = validated wheel)
    (success : (prepare .readyToStage .absent true sources failAfter).result = .prepared) :
    ∃ staged, (prepare .readyToStage .absent true sources failAfter).output = .owned staged ∧
      staged wheel = validated wheel := by
  obtain ⟨staged, output, bytes⟩ := prepared_output_uses_current_wheel_bytes sources failAfter wheel listed success
  exact ⟨staged, output, bytes.trans stable⟩

/-- A same-length update can preserve copy success without preserving bytes. -/
theorem same_size_update_can_stage_different_bytes :
    let validated : List UInt8 := [7, 7]
    let changed : List UInt8 := [7, 9]
    let sources : Files := fun wheel => .bytes (if wheel = .gamma then changed else validated)
    let observed := prepare .readyToStage .absent true sources (fun _ => none)
    observed.result = .prepared ∧
      (∃ staged, observed.output = .owned staged ∧ staged .gamma = .bytes changed) ∧
      changed.length = validated.length ∧ changed ≠ validated := by
  refine ⟨rfl, ⟨_, rfl, rfl⟩, rfl, ?_⟩
  decide

end ReleaseOracle.PyPIWheelPreparation
