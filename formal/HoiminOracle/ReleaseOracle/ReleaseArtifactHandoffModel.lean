import Std.Data.String.ToNat

/- A rerun retains successful job outputs from jobs it did not rerun.
The store represents artifacts visible in one workflow run. Retained names
are immutable, and an artifact ID identifies the stored archive. -/
namespace ReleaseOracle.ReleaseArtifactHandoff

inductive Producer | windows | linux | macos | validate
  deriving DecidableEq, Repr

def Producer.stem : Producer → String
  | .windows => "release-windows-x86_64"
  | .linux => "release-linux-x86_64"
  | .macos => "release-macos-aarch64"
  | .validate => "verified-release"

def Producer.slot : Producer → Nat
  | .windows => 1 | .linux => 2 | .macos => 3 | .validate => 4

def artifactName (producer : Producer) (attempt : Nat) (fixed : Bool := false) : String :=
  if fixed then producer.stem else producer.stem ++ "-" ++ attempt.repr

def artifactId (producer : Producer) (attempt : Nat) : Nat := 10 * attempt + producer.slot

structure Artifact where
  name : String
  id : Nat
  deriving DecidableEq, Repr

structure Receipt where
  succeeded : Bool := false
  artifactId : Option Nat := none
  deriving DecidableEq, Repr

structure State where
  stored : List Artifact := []
  output : Producer → Receipt := fun _ => {}

inductive Reply | acknowledged | storedWithoutReply | missingOutput | refused
  deriving DecidableEq, Repr

inductive UploadResult | acknowledged | storedWithoutReply | missingOutput | refused | conflict
  deriving DecidableEq, Repr

def State.record (state : State) (producer : Producer) (receipt : Receipt) : State :=
  { state with output := fun job => if job = producer then receipt else state.output job }

def upload (state : State) (producer : Producer) (attempt : Nat) (reply : Reply)
    (fixed : Bool := false) : State × UploadResult :=
  let cleared := state.record producer {}
  let name := artifactName producer attempt fixed
  if state.stored.any (fun artifact => artifact.name == name) then (cleared, .conflict)
  else
    let id := artifactId producer attempt
    let stored := { cleared with stored := ⟨name, id⟩ :: state.stored }
    match reply with
    | .acknowledged => (stored.record producer ⟨true, some id⟩, .acknowledged)
    | .missingOutput => (stored.record producer ⟨true, none⟩, .missingOutput)
    | .storedWithoutReply => (stored, .storedWithoutReply)
    | .refused => (cleared, .refused)

def expire (state : State) (id : Nat) : State :=
  { state with stored := state.stored.filter (fun artifact => artifact.id != id) }

inductive Download | missingOutput | notFound (id : Nat) | downloaded (id : Nat)
  deriving DecidableEq, Repr

def download (state : State) (producer : Producer) : Download :=
  match (state.output producer).artifactId with
  | none => .missingOutput
  | some id =>
    if state.stored.any (fun artifact => artifact.id == id) then .downloaded id
    else .notFound id

/-- One nonempty ID per action step. The workflow skips a job with an
    unsuccessful direct dependency and stops after the first download error. -/
def downloads (state : State) : List Producer → List Download
  | [] => []
  | producer :: rest =>
    let result := download state producer
    match result with
    | .downloaded _ => result :: downloads state rest
    | _ => [result]

def consume (state : State) (producers : List Producer) : Option (List Download) :=
  if producers.all (fun producer => (state.output producer).succeeded)
  then some (downloads state producers)
  else none

theorem different_attempts_have_different_names (producer : Producer) (a b : Nat) :
    artifactName producer a = artifactName producer b ↔ a = b := by
  simp [artifactName, Nat.repr_inj]

theorem rerunning_one_job_preserves_other_outputs (state : State) (producer other : Producer)
    (attempt : Nat) (reply : Reply) (separate : other ≠ producer) :
    ((upload state producer attempt reply).1.output other) = state.output other := by
  by_cases occupied : state.stored.any (fun artifact => artifact.name == artifactName producer attempt) <;>
    cases reply <;> simp [upload, occupied, State.record, separate]

theorem lost_upload_reply_gives_no_current_job_output (state : State) (producer : Producer)
    (attempt : Nat) :
    ((upload state producer attempt .storedWithoutReply).1.output producer) = {} := by
  by_cases occupied : state.stored.any (fun artifact => artifact.name == artifactName producer attempt) <;>
    simp [upload, occupied, State.record]

theorem acknowledged_upload_records_stored_id (state : State) (producer : Producer) (attempt : Nat)
    (success : (upload state producer attempt .acknowledged).2 = .acknowledged) :
    let next := (upload state producer attempt .acknowledged).1
    next.output producer = ⟨true, some (artifactId producer attempt)⟩ ∧
      ⟨artifactName producer attempt, artifactId producer attempt⟩ ∈ next.stored := by
  by_cases occupied : state.stored.any (fun artifact => artifact.name == artifactName producer attempt)
  · simp [upload, occupied] at success
  · simp [upload, occupied, State.record]

theorem download_uses_receipt (state : State) (producer : Producer) (id : Nat)
    (success : download state producer = .downloaded id) :
    (state.output producer).artifactId = some id ∧
      ∃ artifact ∈ state.stored, artifact.id = id := by
  cases receipt : (state.output producer).artifactId with
  | none => simp [download, receipt] at success
  | some observed =>
    by_cases available : state.stored.any (fun artifact => artifact.id == observed)
    · simp [download, receipt, available] at success
      subst id
      simpa using (List.any_eq_true.mp available)
    · simp [download, receipt, available] at success

theorem missing_output_cannot_download (state : State) (producer : Producer)
    (missing : (state.output producer).artifactId = none) :
    download state producer = .missingOutput := by
  simp [download, missing]

theorem successful_download_steps_cover_every_producer (state : State) (producers : List Producer)
    (successful : ∀ result ∈ downloads state producers, ∃ id, result = .downloaded id) :
    ∀ producer ∈ producers, ∃ id, (state.output producer).artifactId = some id ∧
      ∃ artifact ∈ state.stored, artifact.id = id := by
  induction producers with
  | nil => simp
  | cons first rest ih =>
    have firstRead : ∃ id, download state first = .downloaded id := by
      apply successful
      cases read : download state first <;> simp [downloads, read]
    obtain ⟨id, read⟩ := firstRead
    intro producer member
    rcases List.mem_cons.mp member with same | later
    · subst producer
      exact ⟨id, download_uses_receipt _ _ _ read⟩
    · apply ih _ producer later
      intro result retained
      exact successful result (by simp [downloads, read, retained])

theorem expire_prevents_read_of_pinned_id (state : State) (producer : Producer) (id : Nat)
    (receipt : (state.output producer).artifactId = some id) :
    download (expire state id) producer = .notFound id := by
  simp [download, expire, receipt, List.any_filter]

namespace ValidatedArchive

-- Byte identities model ZIPs and their embedded checksum manifests separately.
inductive Archive | validated | otherWithManifest | staleManifest
  deriving DecidableEq, Repr

inductive Observation | missingArchive | digestError | checksumError | accepted
  deriving DecidableEq, Repr

def check (receipt downloaded : Option Archive) (requireReceipt : Bool := true) : Observation :=
  match downloaded with
  | none => .missingArchive
  | some archive =>
    if requireReceipt ∧ receipt ≠ some archive then .digestError
    else if archive = .staleManifest then .checksumError
    else .accepted

theorem acceptance_binds_download_to_validation (receipt downloaded : Option Archive)
    (accepted : check receipt downloaded = .accepted) :
    receipt = downloaded ∧ downloaded.isSome = true := by
  cases downloaded with
  | none => simp [check] at accepted
  | some archive =>
    by_cases digestMatch : receipt = some archive
    · simp [digestMatch]
    · simp [check, digestMatch] at accepted

theorem accepted_reads_match (receipt first second : Option Archive)
    (before : check receipt first = .accepted) (after : check receipt second = .accepted) :
    first = second :=
  (acceptance_binds_download_to_validation receipt first before).1.symm.trans
    (acceptance_binds_download_to_validation receipt second after).1

theorem matching_embedded_manifest_does_not_bind_archive_to_validation :
    check (some .validated) (some .otherWithManifest) false = .accepted ∧
      check (some .validated) (some .otherWithManifest) = .digestError := by decide

end ValidatedArchive

namespace ManifestHandoff

open ValidatedArchive (Archive)

inductive Manifest | approved | replacement
  deriving DecidableEq, Repr

inductive Receipt | missing | malformed | supplied (manifest : Manifest)
  deriving DecidableEq, Repr

inductive Result | missingArchive | archiveMismatch | invalidReceipt | checksumMismatch | manifestMismatch | accepted
  deriving DecidableEq, Repr

def canonical : Archive → Manifest
  | .validated => .approved
  | .otherWithManifest | .staleManifest => .replacement

def embedded : Archive → Manifest
  | .validated | .staleManifest => .approved
  | .otherWithManifest => .replacement

def issue (assemblySucceeded : Bool) (manifest : Manifest) : Receipt :=
  if assemblySucceeded then .supplied manifest else .missing

theorem issued_receipt_requires_successful_assembly (succeeded : Bool) (manifest observed : Manifest)
    (receipt : issue succeeded manifest = .supplied observed) :
    succeeded = true ∧ observed = manifest := by
  cases succeeded <;> simp_all [issue]

def checkManifest (receipt : Receipt) (staged : Archive) (requireReceipt := true) : Result :=
  if requireReceipt then
    match receipt with
    | .missing | .malformed => .invalidReceipt
    | .supplied expected =>
      if canonical staged ≠ embedded staged then .checksumMismatch
      else if canonical staged ≠ expected then .manifestMismatch
      else .accepted
  else if canonical staged ≠ embedded staged then .checksumMismatch
  else .accepted

def check (archiveReceipt downloaded : Option Archive) (manifestReceipt : Receipt)
    (replacementAfterUnpack : Option Archive := none) (requireManifestReceipt := true) : Result :=
  match downloaded with
  | none => .missingArchive
  | some archive =>
    if archiveReceipt ≠ some archive then .archiveMismatch
    else checkManifest manifestReceipt (replacementAfterUnpack.getD archive) requireManifestReceipt

theorem successful_verification_uses_both_receipts (archiveReceipt : Option Archive)
    (archive : Archive) (receipt : Receipt) (replacementAfterUnpack : Option Archive)
    (accepted : check archiveReceipt (some archive) receipt replacementAfterUnpack = .accepted) :
    let staged := replacementAfterUnpack.getD archive
    archiveReceipt = some archive ∧ receipt = .supplied (canonical staged) ∧
      embedded staged = canonical staged := by
  dsimp
  by_cases sameZip : archiveReceipt = some archive
  · refine ⟨sameZip, ?_⟩
    let staged := replacementAfterUnpack.getD archive
    change receipt = .supplied (canonical staged) ∧ embedded staged = canonical staged
    have localAccepted : checkManifest receipt staged = .accepted := by
      simpa [check, sameZip, staged] using accepted
    cases receipt with
    | missing | malformed => simp [checkManifest] at localAccepted
    | supplied value =>
      by_cases selfConsistent : canonical staged = embedded staged
      · have agreed : embedded staged = value := by
          simpa [checkManifest, selfConsistent] using localAccepted
        exact ⟨congrArg Receipt.supplied (selfConsistent.trans agreed).symm, selfConsistent.symm⟩
      · simp [checkManifest, selfConsistent] at localAccepted
  · simp [check, sameZip] at accepted

end ManifestHandoff

namespace PlatformAssembly

inductive Kind | standalone | wheel | standaloneSbom | wheelSbom
  deriving DecidableEq, Repr

abbrev Entry := Producer × Kind

inductive Digest | matching | mismatching | missing
  deriving DecidableEq, Repr

structure Archive where
  entries : List Entry
  digest : Digest := .matching
  deriving DecidableEq, Repr

def inventory (producer : Producer) : List Entry :=
  [.standalone, .wheel, .standaloneSbom, .wheelSbom].map (producer, ·)

def sameNames (expected received : List Entry) : Bool :=
  expected.all received.contains && received.all expected.contains

def verified (archive : Archive) : Bool :=
  archive.digest == .matching && archive.entries.eraseDups.length == archive.entries.length

def owns (producer : Producer) (archive : Archive) : Bool :=
  sameNames (inventory producer) archive.entries

structure Transfers where
  windows : Archive := ⟨inventory .windows, .matching⟩
  linux : Archive := ⟨inventory .linux, .matching⟩
  macos : Archive := ⟨inventory .macos, .matching⟩
  checksumsValid : Bool := true

inductive Outcome | rejectedZip | rejectedInventory | rejectedChecksums | assembled
  deriving DecidableEq, Repr

def assembled (input : Transfers) : Outcome :=
  if verified input.windows && verified input.linux && verified input.macos then
    if owns .windows input.windows && owns .linux input.linux && owns .macos input.macos
    then if input.checksumsValid then .assembled else .rejectedChecksums
    else .rejectedInventory
  else .rejectedZip

def legacyAssembles (input : Transfers) : Bool :=
  input.checksumsValid && sameNames (inventory .windows ++ inventory .linux ++ inventory .macos)
    (input.windows.entries ++ input.linux.entries ++ input.macos.entries)

theorem assemblies_require_all_receipts_and_inventories (input : Transfers)
    (success : assembled input = .assembled) :
    (verified input.windows && verified input.linux && verified input.macos) = true ∧
      (owns .windows input.windows && owns .linux input.linux && owns .macos input.macos) = true ∧
      input.checksumsValid = true := by
  by_cases receiptCheck : (verified input.windows && verified input.linux && verified input.macos) = true
  · by_cases inventoryCheck :
        (owns .windows input.windows && owns .linux input.linux && owns .macos input.macos) = true
    · exact ⟨receiptCheck, inventoryCheck, by simpa [assembled, receiptCheck, inventoryCheck] using success⟩
    · simp [assembled, receiptCheck, inventoryCheck] at success
  · simp [assembled, receiptCheck] at success

theorem admitted_entries_belong_to_producer (producer : Producer) (archive : Archive)
    (owner : owns producer archive = true) (entry : Entry) (observed : entry ∈ archive.entries) :
    entry ∈ inventory producer := by
  simp [owns, sameNames, Bool.and_eq_true] at owner
  exact owner.2 entry.1 entry.2 observed

def swapped : Transfers :=
  { windows := ⟨inventory .linux, .matching⟩, linux := ⟨inventory .windows, .matching⟩ }

theorem flat_copy_can_hide_swapped_producers :
    legacyAssembles swapped = true ∧ assembled swapped = .rejectedInventory := by decide

end PlatformAssembly

namespace AssemblyInputOpen

inductive Entry | missing | nonRegular | regular (identity : Nat)
  deriving DecidableEq, Repr

def accepts (inspected opened : Entry) (bindIdentity : Bool := true) : Bool :=
  match inspected, opened with
  | .regular expected, .regular actual => !bindIdentity || expected == actual
  | _, _ => false

theorem accepted_input_is_the_inspected_regular_file (inspected opened : Entry)
    (accepted : accepts inspected opened = true) :
    ∃ identity, inspected = .regular identity ∧ opened = .regular identity := by
  cases inspected <;> cases opened <;> simp_all [accepts]

theorem dropping_identity_accepts_a_replacement :
    accepts (.regular 0) (.regular 1) false = true ∧
      accepts (.regular 0) (.regular 1) = false := by decide

end AssemblyInputOpen

namespace AssemblyOwnership

def acceptsPublication (created beforeRename afterRename : Nat) (bindIdentity := true) : Bool :=
  !bindIdentity || (beforeRename == created && afterRename == created)

def allowsRecovery (recorded : Option Nat) (observed : Nat) (bindIdentity := true) : Bool :=
  !bindIdentity || match recorded with
    | none => true
    | some identity => identity == observed

theorem accepted_publication_has_the_created_identity (created beforeRename afterRename : Nat)
    (accepted : acceptsPublication created beforeRename afterRename = true) :
    beforeRename = created ∧ afterRename = created := by
  simpa [acceptsPublication] using accepted

theorem recovery_with_a_receipt_owns_the_observed_directory (recorded observed : Nat)
    (authorized : allowsRecovery (some recorded) observed = true) :
    recorded = observed := by
  simpa [allowsRecovery] using authorized

def copyTarget (created opened atCreate : Nat) (useHandle := true) : Option Nat :=
  if opened != created then none else some (if useHandle then opened else atCreate)

theorem copied_file_is_created_in_the_owned_directory (created opened atCreate target : Nat)
    (copied : copyTarget created opened atCreate = some target) : target = created := by
  by_cases same : opened = created <;> simp_all [copyTarget]

def stageCleanup (inspected opened atUnlink atRemovalCheck : Nat) (useHandle := true) :
    Option Nat × Option Nat :=
  if opened != inspected then (none, none)
  else if useHandle then
    (some opened, if atRemovalCheck == inspected then some inspected else none)
  else (some atUnlink, some atRemovalCheck)

theorem stage_cleanup_authorizes_only_the_inspected_directory
    (inspected opened atUnlink atRemovalCheck : Nat) :
    let (marker, directory) := stageCleanup inspected opened atUnlink atRemovalCheck
    (marker = none ∨ marker = some inspected) ∧
      (directory = none ∨ directory = some inspected) := by
  by_cases openedMatches : opened = inspected
  · by_cases removalMatches : atRemovalCheck = inspected <;>
      simp [stageCleanup, openedMatches, removalMatches]
  · simp [stageCleanup, openedMatches]

def draftCleanupTarget (opened atPath : Nat) (available : Bool)
    (useOpened := true) : Option Nat :=
  if available && (useOpened || opened == atPath) then some opened else none

theorem available_draft_is_reclaimed_in_the_opened_stage (opened atPath : Nat) :
    draftCleanupTarget opened atPath true = some opened := by
  simp [draftCleanupTarget]

inductive FailedPublication | collision | cleanupFailed
  deriving DecidableEq, Repr

def afterPublicationCollision (reclaimed : Option Nat) : FailedPublication :=
  if reclaimed.isSome then .collision else .cleanupFailed

theorem bound_recovery_preserves_the_collision_error (opened atPath : Nat) :
    afterPublicationCollision (draftCleanupTarget opened atPath true) = .collision := by
  simp [available_draft_is_reclaimed_in_the_opened_stage, afterPublicationCollision]

theorem reopened_stage_can_mask_the_collision_error :
    afterPublicationCollision (draftCleanupTarget 0 1 true false) = .cleanupFailed ∧
      afterPublicationCollision (draftCleanupTarget 0 1 true) = .collision := by decide

theorem busy_draft_prevents_cleanup (opened atPath : Nat) :
    draftCleanupTarget opened atPath false = none := by
  simp [draftCleanupTarget]

def removalTarget (expected atCheck : Nat) (entryInParent entryAtPath : Option Nat)
    (bindParent := true) : Option Nat :=
  if expected != atCheck then none
  else if bindParent then entryInParent else entryAtPath

theorem final_removal_uses_the_entry_in_the_checked_parent
    (expected atCheck : Nat) (entryInParent entryAtPath : Option Nat) :
    removalTarget expected atCheck entryInParent entryAtPath =
      if expected = atCheck then entryInParent else none := by
  by_cases same : expected = atCheck <;> simp [removalTarget, same]

theorem reopening_parent_can_remove_a_different_directory :
    removalTarget 0 0 (some 0) (some 1) false = some 1 ∧
      removalTarget 0 0 (some 0) (some 1) = some 0 := by decide

theorem parent_binding_does_not_make_the_child_check_atomic :
    removalTarget 0 0 (some 1) (some 1) = some 1 := by decide

end AssemblyOwnership

namespace DraftClaim

-- One recognized child remains in the original stage. Natural numbers
-- stand for equivalence classes of filesystem identities.
inductive Marker | missing | invalid | empty | recorded (identity : Nat)
  deriving DecidableEq, Repr

inductive Verdict | cleared | unexpectedContents | invalidMarker | missingReceipt | changedIdentity
  deriving DecidableEq, Repr

def checkMarker (marker : Marker) (observed : Nat) (privateSlot : Bool) : Verdict :=
  match marker with
  | .missing => .unexpectedContents
  | .invalid => .invalidMarker
  | .empty => if privateSlot then .missingReceipt else .cleared
  | .recorded id =>
    if AssemblyOwnership.allowsRecovery (some id) observed then .cleared else .changedIdentity

def inspect (claim : Option Nat) (marker : Marker) (observed : Nat) (privateSlot : Bool) : Verdict :=
  let evidence := checkMarker marker observed privateSlot
  if evidence ≠ .cleared then evidence
  else if AssemblyOwnership.allowsRecovery claim observed then .cleared else .changedIdentity

theorem rewritten_receipt_cannot_override_live_claim :
    inspect (some 0) (.recorded 1) 1 true = .changedIdentity ∧
    inspect none (.recorded 1) 1 true = .cleared := by decide

theorem marker_permits_only_matching_or_legacy_drafts
    (marker : Marker) (observed : Nat) (privateSlot : Bool) :
    checkMarker marker observed privateSlot = .cleared ↔
      marker = .recorded observed ∨ (marker = .empty ∧ privateSlot = false) := by
  cases marker <;> cases privateSlot <;> simp [checkMarker, AssemblyOwnership.allowsRecovery]

theorem live_cleanup_requires_both_identities
    (claimed observed : Nat) (marker : Marker) (privateSlot : Bool) :
    inspect (some claimed) marker observed privateSlot = .cleared ↔
      claimed = observed ∧ (marker = .recorded observed ∨
        (marker = .empty ∧ privateSlot = false)) := by
  rw [← marker_permits_only_matching_or_legacy_drafts]
  cases h : checkMarker marker observed privateSlot <;>
    simp [inspect, h, AssemblyOwnership.allowsRecovery]

-- Losing a claim can only turn an identity refusal into permission.
-- An invalid marker or a missing private receipt still fails first.
theorem losing_claim_changes_decision_iff
    (claimed observed : Nat) (marker : Marker) (privateSlot : Bool) :
    inspect (some claimed) marker observed privateSlot ≠ inspect none marker observed privateSlot ↔
      claimed ≠ observed ∧ (marker = .recorded observed ∨
        (marker = .empty ∧ privateSlot = false)) := by
  rw [← marker_permits_only_matching_or_legacy_drafts]
  cases h : checkMarker marker observed privateSlot <;>
    simp [inspect, h, AssemblyOwnership.allowsRecovery]

end DraftClaim

namespace StageParentLease

def target (leased atCheck atUse : Nat) (useLease := true) : Option Nat :=
  if leased != atCheck then none
  else some (if useLease then leased else atUse)

theorem stage_operation_uses_the_leased_parent (leased atCheck atUse selected : Nat)
    (accepted : target leased atCheck atUse = some selected) : selected = leased := by
  by_cases current : leased = atCheck <;> simp_all [target]

theorem stale_parent_check_refuses_the_stage_operation (leased atCheck atUse : Nat)
    (stale : leased ≠ atCheck) : target leased atCheck atUse = none := by
  simp [target, stale]

theorem checking_the_path_then_reopening_it_can_target_a_different_owner :
    target 0 0 1 false = some 1 ∧ target 0 0 1 = some 0 := by decide

end StageParentLease

namespace StagePublicationParents

structure Inputs where
  stageAtPathOwned : Bool := true
  outputAtPathOwned : Bool := true
  approvedDraftAtName : Bool := true
  leasedOutputOccupied : Bool := false
  deriving DecidableEq, Repr

structure Move where
  fromOpenedStage : Bool
  intoLeasedParent : Bool
  carriesApprovedDraft : Bool
  deriving DecidableEq, Repr

def rename (input : Inputs) (bindSource := true) (bindOutput := true) : Option Move :=
  let fromOpenedStage := bindSource || input.stageAtPathOwned
  let intoLeasedParent := bindOutput || input.outputAtPathOwned
  if intoLeasedParent && input.leasedOutputOccupied then none
  else some ⟨fromOpenedStage, intoLeasedParent, fromOpenedStage && input.approvedDraftAtName⟩

def accepted (input : Inputs) (move : Option Move) : Bool :=
  match move with
  | none => false
  | some effect =>
    effect.carriesApprovedDraft && effect.intoLeasedParent &&
      input.stageAtPathOwned && input.outputAtPathOwned

theorem bound_rename_moves_only_between_opened_parents
    (input : Inputs) (effect : Move) (committed : rename input = some effect) :
    effect.fromOpenedStage = true ∧ effect.intoLeasedParent = true := by
  cases occupied : input.leasedOutputOccupied <;> simp_all [rename]
  subst effect
  exact ⟨rfl, rfl⟩

theorem late_output_inside_the_lease_prevents_the_move (input : Inputs)
    (occupied : input.leasedOutputOccupied = true) : rename input = none := by
  simp [rename, occupied]

theorem reopening_the_paths_can_move_a_foreign_draft_before_rejecting :
    let input : Inputs := { stageAtPathOwned := false, outputAtPathOwned := false }
    rename input false false = some ⟨false, false, false⟩ ∧
      accepted input (rename input false false) = false ∧
      rename input = some ⟨true, true, true⟩ := by decide

theorem relative_rename_still_uses_the_child_name_at_commit :
    let input : Inputs := { approvedDraftAtName := false }
    rename input = some ⟨true, true, false⟩ ∧ accepted input (rename input) = false := by decide

end StagePublicationParents

namespace PrivateDraftHandoff

inductive Draft | absent | approved | substitute | contender
  deriving DecidableEq, Repr

structure Stage where
  draft : Draft
  privateDraft : Draft
  deriving DecidableEq, Repr

def restore (stage : Stage) : Stage :=
  if stage.draft = .absent then ⟨stage.privateDraft, .absent⟩ else stage

def publishChecked (checked atRename : Draft) (occupied : Bool) : Option Draft :=
  if checked == .approved && !occupied then some atRename else none

def reclaimAllowed (stage : Stage) (hasReceipt : Bool) : Bool :=
  hasReceipt && stage.draft == .absent && stage.privateDraft == .approved

theorem unapproved_capture_cannot_authorize_publication (checked atRename : Draft)
    (occupied : Bool) (different : checked ≠ .approved) :
    publishChecked checked atRename occupied = none := by
  simp [publishChecked, different]

theorem occupied_restore_preserves_both_private_entries (stage : Stage)
    (occupied : stage.draft ≠ .absent) : restore stage = stage := by
  simp [restore, occupied]

theorem private_recovery_requires_a_receipt_for_the_only_draft (stage : Stage)
    (hasReceipt : Bool) (reclaims : reclaimAllowed stage hasReceipt = true) :
    hasReceipt = true ∧ stage.draft = .absent ∧ stage.privateDraft = .approved := by
  simpa [reclaimAllowed, Bool.and_eq_true, and_assoc] using reclaims

theorem changing_the_private_name_after_its_check_can_still_affect_the_move :
    publishChecked .approved .substitute false = some .substitute := by decide

-- Here a present marker contains the original receipt. An unmarked stage
-- has no marker file, distinct from an empty receipt before capture.
inductive Remainder
  | marked (entries : Stage)
  | unmarked (entries : Stage)
  | gone
  deriving DecidableEq, Repr

inductive Verdict | cleared | unexpectedContents | changedIdentity
  deriving DecidableEq, Repr

def vacant : Stage := ⟨.absent, .absent⟩

def inspect : Remainder → Verdict
  | .gone => .cleared
  | .unmarked entries => if entries = vacant then .cleared else .unexpectedContents
  | .marked entries =>
    if entries = vacant then .cleared
    else if entries.draft != .absent && entries.privateDraft != .absent then .unexpectedContents
    else if entries.draft == .approved || reclaimAllowed entries true then .cleared
    else .changedIdentity

inductive Cut | beforeDraft | afterDraft | afterMarker | complete
  deriving DecidableEq, Repr

-- A cut bounds how far cleanup may proceed. Retrying never recreates
-- a missing stage or a marker already removed by an earlier attempt.
def attempt (before : Remainder) (cut : Cut) : Remainder :=
  if inspect before ≠ .cleared then before
  else match before, cut with
    | .gone, _ | _, .complete => .gone
    | _, .beforeDraft => before
    | .marked _, .afterDraft => .marked vacant
    | _, _ => .unmarked vacant

def retry (before : Remainder) : Verdict × Remainder :=
  (inspect before, attempt before .complete)

theorem only_original_or_vacant_can_clear (before : Remainder) :
    inspect before = .cleared ↔
      before = .gone ∨ before = .unmarked vacant ∨ before = .marked vacant ∨
      before = .marked ⟨.approved, .absent⟩ ∨ before = .marked ⟨.absent, .approved⟩ := by
  cases before with
  | gone => decide
  | unmarked entries => simp [inspect]
  | marked entries =>
    rcases entries with ⟨draft, privateDraft⟩
    cases draft <;> cases privateDraft <;> decide

theorem two_names_take_precedence_over_identity (draft privateDraft : Draft)
    (left : draft ≠ .absent) (right : privateDraft ≠ .absent) :
    inspect (.marked ⟨draft, privateDraft⟩) = .unexpectedContents := by
  simp [inspect, vacant, left, right]

-- No other writer changes the stage during this sequence of retries.
theorem refusal_preserves_all_entries (before : Remainder) (cuts : List Cut)
    (refused : inspect before ≠ .cleared) : cuts.foldl attempt before = before := by
  induction cuts with
  | nil => rfl
  | cons cut rest ih => simpa [attempt, refused] using ih

theorem further_retries_repeat_the_first_observation (before : Remainder) (cuts : List Cut) :
    retry (cuts.foldl attempt before) = retry before := by
  induction cuts generalizing before with
  | nil => rfl
  | cons cut rest ih =>
    rw [List.foldl_cons, ih]
    by_cases clears : inspect before = .cleared
    · rcases (only_original_or_vacant_can_clear before).mp clears with h | h | h | h | h <;>
        subst before <;> cases cut <;> decide
    · simp [attempt, clears]

end PrivateDraftHandoff

namespace AssemblyRecovery

inductive Stage | absent | empty | marked | partialCopy | checksumDraft | ready | foreign
  deriving DecidableEq, Repr

inductive Output | absent | contender | installed
  deriving DecidableEq, Repr

inductive Cut | beforeMarker | duringCopy | duringChecksum | beforeInstall | afterInstall | duringCleanup
  deriving DecidableEq, Repr

structure State where
  stage : Stage
  output : Output
  parentBusy : Bool := false
  draftBusy : Bool := false
  deriving DecidableEq, Repr

def afterExit : Cut → State
  | .beforeMarker => ⟨.empty, .absent, false, false⟩
  | .duringCopy => ⟨.partialCopy, .absent, false, false⟩
  | .duringChecksum => ⟨.checksumDraft, .absent, false, false⟩
  | .beforeInstall => ⟨.ready, .absent, false, false⟩
  | .afterInstall => ⟨.marked, .installed, false, false⟩
  | .duringCleanup => ⟨.partialCopy, .absent, false, false⟩

inductive Decision | busy | foreignStage | destinationExists | assembled
  deriving DecidableEq, Repr

def retry (state : State) : Decision × State :=
  if state.parentBusy || state.draftBusy then (.busy, state)
  else if state.stage = .foreign then (.foreignStage, state)
  else if state.output ≠ .absent then (.destinationExists, { state with stage := .absent })
  else (.assembled, { state with stage := .absent, output := .installed })

def offerPublication (output : Output) (exclusive : Bool := true) : Output :=
  if !exclusive || output = .absent then .installed else output

theorem retry_leaves_an_occupied_destination (state : State) (occupied : state.output ≠ .absent) :
    (retry state).2.output = state.output := by
  by_cases busy : (state.parentBusy || state.draftBusy) = true
  · simp [retry, busy]
  by_cases foreignStage : state.stage = .foreign <;> simp [retry, busy, foreignStage, occupied]

theorem busy_retry_does_not_reclaim (state : State)
    (busy : (state.parentBusy || state.draftBusy) = true) : retry state = (.busy, state) := by
  simp [retry, busy]

theorem retry_reclaims_stage_after_every_interruption (cut : Cut) :
    (retry (afterExit cut)).2.stage = .absent ∧ (retry (afterExit cut)).2.output = .installed := by
  cases cut <;> decide

theorem exclusive_publication_leaves_late_contender :
    offerPublication .contender = .contender ∧ offerPublication .contender false = .installed := by decide

end AssemblyRecovery

namespace PublicationCleanup
open PrivateDraftHandoff

-- The destination is occupied once the exclusive rename has either
-- installed the approved draft or encountered a late contender.
structure State where
  output : AssemblyRecovery.Output
  stage : Remainder
  deriving DecidableEq, Repr

inductive Result | published | occupied | cleanupFailed (collisionContext : Bool)
  deriving DecidableEq, Repr

def afterRename (contender : Bool) : State :=
  let prior := if contender then AssemblyRecovery.Output.contender else .absent
  let output := AssemblyRecovery.offerPublication prior
  ⟨output, .marked (if output == .installed then vacant else ⟨.absent, .approved⟩)⟩

def cleanup (state : State) (cut : Cut) : State :=
  { state with stage := attempt state.stage cut }

def finish (contender : Bool) (cut : Cut) : Result × State :=
  let state := cleanup (afterRename contender) cut
  let collision := state.output == .contender
  let result := if state.stage != .gone then Result.cleanupFailed collision
    else if collision then .occupied else .published
  (result, state)

-- On re-entry no rename has been attempted. Even an existing destination
-- is checked only after recovery, so its collision cannot be the context
-- of a failure here.
def reenter (state : State) (cut : Cut) : Result × State :=
  let next := cleanup state cut
  if next.stage != .gone then (.cleanupFailed false, next)
  else if next.output == .absent then (.published, { next with output := .installed })
  else (.occupied, next)

theorem cleanup_error_retains_the_collision :
    finish true .beforeDraft =
    (.cleanupFailed true, afterRename true) := by decide

theorem finish_reports_remaining_work (contender : Bool) (cut : Cut) :
    (finish contender cut).2.output = (afterRename contender).output ∧
    ((finish contender cut).1 = .cleanupFailed contender ↔
      (finish contender cut).2.stage ≠ .gone) := by
  cases contender <;> cases cut <;> decide

theorem retry_with_occupied_output (state : State) (cut : Cut)
    (occupied : state.output ≠ .absent) :
    reenter state cut =
      (if (cleanup state cut).stage = .gone then .occupied else .cleanupFailed false,
        cleanup state cut) := by
  by_cases done : (cleanup state cut).stage = .gone <;>
    simp [reenter, done, show (cleanup state cut).output ≠ .absent from occupied]

def retries (state : State) (cuts : List Cut) : State :=
  cuts.foldl (fun current cut => (reenter current cut).2) state

theorem retries_preserve_the_winner (state : State) (cuts : List Cut)
    (occupied : state.output ≠ .absent) :
    retries state cuts = { state with stage := cuts.foldl attempt state.stage } := by
  induction cuts generalizing state with
  | nil => rfl
  | cons cut rest ih =>
    change retries (reenter state cut).2 rest = _
    rw [retry_with_occupied_output state cut occupied]
    exact ih (cleanup state cut) occupied

-- In the absence of further writers, the next fault-free attempt reclaims
-- all remaining work, even after an arbitrary sequence of cleanup failures.
theorem retry_after_failures (contender : Bool) (first : Cut) (cuts : List Cut) :
    reenter (retries (finish contender first).2 cuts) .complete =
      (.occupied, { afterRename contender with stage := .gone }) := by
  have winner : (afterRename contender).output ≠ .absent := by cases contender <;> decide
  have occupied : (finish contender first).2.output ≠ .absent := by
    rw [(finish_reports_remaining_work contender first).1]
    exact winner
  rw [retries_preserve_the_winner _ _ occupied]
  have done := congrArg Prod.snd
    (further_retries_repeat_the_first_observation (afterRename contender).stage (first :: cuts))
  change attempt (cuts.foldl attempt (finish contender first).2.stage) .complete =
    attempt (afterRename contender).stage .complete at done
  have cleared : attempt (afterRename contender).stage .complete = .gone := by
    cases contender <;> decide
  simp [reenter, cleanup, done, cleared, (finish_reports_remaining_work contender first).1, winner]

end PublicationCleanup

end ReleaseOracle.ReleaseArtifactHandoff
