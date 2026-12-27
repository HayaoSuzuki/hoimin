import ReleaseOracle.ReleaseArtifactHandoffModel
import ReleaseOracle.ReleaseLegacyChecksum
import ReleaseOracle.ReleaseRecoveryITF
import ReleaseOracle.ReleaseRecoveryRetry
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseArtifactHandoffAuditMain

open ReleaseOracle.ReleaseArtifactHandoff
open Lean (Json toJson)

private inductive Consumer | validate | archiveSmoke | linuxAbi | attest | publish

private def Consumer.jobName : Consumer → String
  | .validate => "validate" | .archiveSmoke => "archive-smoke" | .linuxAbi => "linux-abi"
  | .attest => "attest" | .publish => "publish"

private def Consumer.producers : Consumer → List Producer
  | .validate => [.windows, .linux, .macos]
  | _ => [.validate]

private def jobName : Producer → String
  | .windows => "windows-wheel" | .linux => "linux-wheel" | .macos => "macos-wheel"
  | .validate => "validate"

private inductive Event
  | upload (producer : Producer) (attempt : Nat) (reply : Reply := .acknowledged)
  | expire (producer : Producer) (attempt : Nat)
  | read (consumer : Consumer) (attempt : Nat := 1)

private def firstBuild : List Event := [.upload .windows 1, .upload .linux 1, .upload .macos 1]

private def allConsumers (attempt : Nat := 1) : List Event :=
  [.read .archiveSmoke attempt, .read .linuxAbi attempt, .read .attest attempt, .read .publish attempt]

private def fixtures : List (String × List Event) := [
  ("initial_release", firstBuild ++ [.read .validate, .upload .validate 1] ++ allConsumers),
  ("full_rerun_keeps_previous_archives", firstBuild ++ [.read .validate, .upload .validate 1,
    .upload .windows 2, .upload .linux 2, .upload .macos 2, .read .validate 2,
    .upload .validate 2] ++ allConsumers 2),
  ("rerun_one_failed_build_retains_two_earlier_receipts", [.upload .windows 1,
    .upload .linux 1 .storedWithoutReply, .upload .macos 1, .read .validate,
    .upload .linux 2, .read .validate 2, .upload .validate 2] ++ allConsumers 2),
  ("validate_retry_ignores_archive_with_lost_upload_reply", firstBuild ++ [
    .read .validate, .upload .validate 1 .storedWithoutReply, .read .archiveSmoke,
    .read .validate 2, .upload .validate 2] ++ allConsumers 2),
  ("downstream_retry_keeps_original_validated_id", firstBuild ++ [
    .read .validate, .upload .validate 1] ++ allConsumers ++ [.read .publish 2]),
  ("missing_output_fails_individual_download", [.upload .windows 1,
    .upload .linux 1 .missingOutput, .upload .macos 1, .read .validate]),
  ("missing_platform_archive_cannot_be_replaced_by_an_older_attempt", firstBuild ++ [
    .upload .linux 2, .expire .linux 2, .read .validate 2]),
  ("missing_validated_archive_cannot_be_replaced_by_an_older_attempt", firstBuild ++ [
    .read .validate, .upload .validate 1, .read .validate 2, .upload .validate 2,
    .expire .validate 2] ++ allConsumers 2),
  ("failed_validation_does_not_expose_previous_successful_output", firstBuild ++ [
    .read .validate, .upload .validate 1, .read .validate 2, .upload .validate 2 .refused,
    .read .publish 2]),
  ("missing_validated_output_cannot_download_all_archives", firstBuild ++ [
    .read .validate, .upload .validate 1 .missingOutput] ++ allConsumers)
]

private def replyName : Reply → String
  | .acknowledged => "acknowledged" | .storedWithoutReply => "stored_without_reply"
  | .missingOutput => "missing_output" | .refused => "refused"

private def uploadResultName : UploadResult → String
  | .acknowledged => "acknowledged" | .storedWithoutReply => "stored_without_reply"
  | .missingOutput => "missing_output" | .refused => "refused" | .conflict => "conflict"

private def eventJson : Event → Json
  | .upload job attempt reply =>
    Json.mkObj [("event", .str "upload"), ("job", .str (jobName job)), ("attempt", toJson attempt),
      ("reply", .str (replyName reply))]
  | .expire job attempt =>
    Json.mkObj [("event", .str "expire"), ("id", toJson (artifactId job attempt))]
  | .read job attempt =>
    Json.mkObj [("event", .str "download"), ("job", .str job.jobName), ("attempt", toJson attempt)]

private def downloadJson : Download → Json
  | .missingOutput => .arr #[.str "missing_output", .null]
  | .notFound id => .arr #[.str "not_found", toJson id]
  | .downloaded id => .arr #[.str "downloaded", toJson id]

private def replay (fixed useCurrentAttempt : Bool) (state : State) : List Event → List Json
  | [] => []
  | .upload producer attempt reply :: rest =>
    let (updated, result) := upload state producer attempt reply fixed
    let observation := Json.mkObj [("artifact", .str (artifactName producer attempt fixed)),
      ("result", .str (uploadResultName result))]
    observation :: replay fixed useCurrentAttempt updated rest
  | .expire producer attempt :: rest =>
    .null :: replay fixed useCurrentAttempt (expire state (artifactId producer attempt)) rest
  | .read consumer attempt :: rest =>
    let inputs := if useCurrentAttempt then
      { state with output := fun producer =>
        { state.output producer with artifactId := some (artifactId producer attempt) } }
      else state
    let observation := match consume inputs consumer.producers with
      | none => .null
      | some results => .arr (results.map downloadJson).toArray
    observation :: replay fixed useCurrentAttempt state rest

private def selectionCorpus : String := String.join <| fixtures.map fun (id, events) =>
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str id),
    ("events", .arr (events.map eventJson).toArray),
    ("expected", .arr (replay false false {} events).toArray)]).compress ++ "\n"

private def receiptCases : List (String × Option ValidatedArchive.Archive × Option ValidatedArchive.Archive) := [
  ("validated_archive", some .validated, some .validated),
  ("missing_validation_digest", none, some .validated),
  ("unavailable_validated_zip", some .validated, none),
  ("different_zip_with_matching_embedded_manifest", some .validated, some .otherWithManifest),
  ("different_zip_with_stale_embedded_manifest", some .validated, some .staleManifest)
]

private def archiveName : ValidatedArchive.Archive → String
  | .validated => "validated" | .otherWithManifest => "consistent" | .staleManifest => "stale"

private def observationName : ValidatedArchive.Observation → String
  | .missingArchive => "missing_archive" | .digestError => "digest_error"
  | .checksumError => "checksum_error" | .accepted => "accepted"

private def receiptCorpus : String := String.join <| receiptCases.map fun (id, receipt, downloaded) =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "validated-archive-digest"), ("id", .str id),
    ("receipt", toJson (receipt.map archiveName)), ("downloaded", toJson (downloaded.map archiveName)),
    ("expected", .str (observationName (ValidatedArchive.check receipt downloaded))),
    ("checksums_only", .str (observationName (ValidatedArchive.check receipt downloaded false)))
  ]).compress ++ "\n"

private structure ManifestFixture where
  id : String
  receipt : ManifestHandoff.Receipt := .supplied .approved
  receivedZip : Option ValidatedArchive.Archive := some .validated
  downloaded : Option ValidatedArchive.Archive := some .validated
  afterUnpack : Option ValidatedArchive.Archive := none

private def manifestFixtures : List ManifestFixture := [
  { id := "validated_manifest_reaches_all_consumers" },
  { id := "consistent_replacement_after_unpack", afterUnpack := some .otherWithManifest },
  { id := "consistent_replacement_before_upload", receivedZip := some .otherWithManifest,
    downloaded := some .otherWithManifest },
  { id := "checksums_disagree_with_installed_files", afterUnpack := some .staleManifest },
  { id := "missing_validation_manifest_receipt", receipt := .missing },
  { id := "malformed_validation_manifest_receipt", receipt := .malformed },
  { id := "matching_manifest_cannot_override_zip_receipt", receivedZip := some .otherWithManifest },
  { id := "changed_build_is_valid_with_its_own_receipts", receipt := .supplied .replacement,
    receivedZip := some .otherWithManifest, downloaded := some .otherWithManifest }
]

private def manifestReceiptName : ManifestHandoff.Receipt → String
  | .missing => "missing" | .malformed => "malformed"
  | .supplied .approved => "validated" | .supplied .replacement => "consistent"

private def manifestResultName : ManifestHandoff.Result → String
  | .missingArchive => "missing_archive" | .archiveMismatch => "archive_mismatch"
  | .invalidReceipt => "invalid_receipt" | .checksumMismatch => "checksum_mismatch"
  | .manifestMismatch => "manifest_mismatch" | .accepted => "accepted"

private def observeManifest (fixture : ManifestFixture) (requireReceipt := true) :
    ManifestHandoff.Result :=
  ManifestHandoff.check fixture.receivedZip fixture.downloaded fixture.receipt fixture.afterUnpack requireReceipt

private def manifestCorpus : String := String.join <| manifestFixtures.map fun fixture =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "validation-manifest-handoff"), ("id", .str fixture.id),
    ("manifest_receipt", .str (manifestReceiptName fixture.receipt)),
    ("archive_receipt", toJson (fixture.receivedZip.map archiveName)),
    ("downloaded", toJson (fixture.downloaded.map archiveName)),
    ("after_unpack", toJson (fixture.afterUnpack.map archiveName)),
    ("expected", .str (manifestResultName (observeManifest fixture)))
  ]).compress ++ "\n"

private def assemblyCases : List (String × PlatformAssembly.Transfers) :=
  let windows := PlatformAssembly.inventory .windows
  let linux := PlatformAssembly.inventory .linux
  [
    ("all_platforms_own_four_files", {}),
    ("swap_windows_and_linux_archives", PlatformAssembly.swapped),
    ("windows_archive_overlaps_linux_archive", { windows := ⟨windows ++ linux.take 1, .matching⟩ }),
    ("same_member_occurs_twice_in_one_archive", { windows := ⟨windows ++ windows.take 1, .matching⟩ }),
    ("windows_missing_one_file", { windows := ⟨windows.drop 1, .matching⟩ }),
    ("missing_windows_digest", { windows := ⟨windows, .missing⟩ }),
    ("wrong_windows_digest", { windows := ⟨windows, .mismatching⟩ }),
    ("verified_archives_with_invalid_sbom_binding", { checksumsValid := false })
  ]

private def entryKey : PlatformAssembly.Entry → String
  | (producer, kind) => jobName producer ++ ":" ++ match kind with
    | .standalone => "standalone" | .wheel => "wheel"
    | .standaloneSbom => "standalone-sbom" | .wheelSbom => "wheel-sbom"

private def platformArchiveJson (archive : PlatformAssembly.Archive) : Json :=
  let digest := match archive.digest with
    | .matching => "match" | .mismatching => "mismatch" | .missing => "missing"
  Json.mkObj [("files", toJson (archive.entries.map entryKey)), ("digest", .str digest)]

private def assemblyCorpus : String := String.join <| assemblyCases.map fun (id, input) =>
  let status := match PlatformAssembly.assembled input with
    | .assembled => "assembled" | .rejectedZip => "rejected_zip" | .rejectedInventory => "rejected_inventory"
    | .rejectedChecksums => "rejected_checksums"
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly"), ("id", .str id),
    ("archives", Json.mkObj [
      ("windows-wheel", platformArchiveJson input.windows), ("linux-wheel", platformArchiveJson input.linux),
      ("macos-wheel", platformArchiveJson input.macos)]),
    ("checksums_valid", toJson input.checksumsValid), ("expected", .str status),
    ("flat_copy_would_pass", toJson (PlatformAssembly.legacyAssembles input))
  ]).compress ++ "\n"

private def recoveryCuts : List (String × AssemblyRecovery.Cut) := [
  ("before-marker", .beforeMarker), ("during-copy", .duringCopy), ("during-checksum", .duringChecksum),
  ("before-install", .beforeInstall), ("after-install", .afterInstall), ("during-cleanup", .duringCleanup)
]

private def recoveryStage : AssemblyRecovery.Stage → String
  | .absent => "absent" | .empty => "empty" | .marked => "marked" | .partialCopy => "partial"
  | .checksumDraft => "checksum_draft" | .ready => "ready" | .foreign => "foreign"

private def recoveryCorpus : String := String.join <| recoveryCuts.map fun (name, cut) =>
  let exited := AssemblyRecovery.afterExit cut
  let (decision, retried) := AssemblyRecovery.retry exited
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-recovery"), ("id", .str name),
    ("cut", .str name), ("stage_after_exit", .str (recoveryStage exited.stage)),
    ("published_after_exit", toJson (exited.output == .installed)),
    ("published_after_retry", toJson (retried.output == .installed)),
    ("retry_allowed", toJson (decision == .assembled)), ("stage_reclaimed", toJson (retried.stage == .absent))
  ]).compress ++ "\n"

namespace RetryLease
open RecoveryTrace

structure Case where
  stage : AssemblyRecovery.Stage
  occupied : Bool

def cases : List Case :=
  [AssemblyRecovery.Stage.partialCopy, .checksumDraft, .foreign].flatMap fun stage =>
    [⟨stage, false⟩, ⟨stage, true⟩]

def Case.id (c : Case) : String :=
  recoveryStage c.stage ++ (if c.occupied then "_occupied" else "_free")

-- Recreate the locks on each call. Until the final call every refusal
-- must leave the same physical stage available for the following attempt.
def Case.attempts (c : Case) : List Frame :=
  let free : Frame := { stage := c.stage, output := if c.occupied then .contender else .absent }
  let parent := { free with phase := .reclaiming .a }
  if c.stage == .foreign then [parent, free, free]
  else [parent, { parent with busy := true }, { free with busy := true }, free]

def report (result : String) (final : AssemblyRecovery.State) : Json :=
  Json.mkObj [
    ("result", .str result), ("stage", .str (recoveryStage final.stage)),
    ("output", .str (match final.output with
      | .absent => "absent" | .contender => "contender" | .installed => "installed"))]

def observation (s : Frame) : Json :=
  match retryOutcome s .b with
  | none => .null
  | some (decision, final) =>
    let result := match decision with
      | .busy => if s.phase.owner.isSome then "parent_busy" else "draft_busy"
      | .foreignStage => "foreign"
      | .destinationExists => "occupied"
      | .assembled => "assembled"
    report result final

def corpus : String := String.join <| cases.map fun c =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "strict"), ("kind", .str "assembly-lease"),
    ("id", .str c.id), ("stage", .str (recoveryStage c.stage)), ("occupied", toJson c.occupied),
    ("attempts", .arr (c.attempts.map fun s => Json.mkObj [
      ("parent_busy", toJson s.phase.owner.isSome), ("draft_busy", toJson s.busy),
      ("expected", observation s)]).toArray)
  ]).compress ++ "\n"

def variants : List (String × (Frame → Json)) := [
  ("checks_draft_before_parent", fun s =>
    if s.busy then report "draft_busy" (snapshot s) else observation s),
  ("ignores_draft_lease", fun s => observation { s with busy := false }),
  ("reclaims_unrecognized_stage", fun s =>
    if s.stage == .foreign && s.phase.owner.isNone then observation { s with stage := .empty }
    else observation s),
  ("checks_output_before_draft_lease", fun s =>
    if s.output != .absent && s.busy && s.phase.owner.isNone then report "occupied" (snapshot s)
    else observation s)]

end RetryLease

private def assemblyInputCases : List (String × AssemblyInputOpen.Entry) := [
  ("unchanged", .regular 0), ("replacement", .regular 1), ("missing", .missing),
  ("directory", .nonRegular)
]

private def assemblyInputCorpus : String := String.join <| assemblyInputCases.map fun (id, opened) =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-input"), ("id", .str id),
    ("accepted", toJson (AssemblyInputOpen.accepts (.regular 0) opened))
  ]).compress ++ "\n"

private def assemblyOwnershipCases : List (String × Nat × Nat) := [
  ("unchanged", 0, 0), ("before-rename", 1, 1), ("after-rename", 0, 1)
]

private def assemblyOwnershipCorpus : String := String.join <| assemblyOwnershipCases.map fun
    (id, beforeRename, afterRename) =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-ownership"), ("id", .str id),
    ("accepted", toJson (AssemblyOwnership.acceptsPublication 0 beforeRename afterRename)),
    ("reclaimable", toJson (AssemblyOwnership.allowsRecovery (some 0) beforeRename))
  ]).compress ++ "\n"

private def assemblyCopyCases : List (String × Nat × Nat) := [
  ("before-open", 1, 1), ("after-open", 0, 1)
]

private def assemblyCopyCorpus : String := String.join <| assemblyCopyCases.map fun
    (id, opened, atCreate) =>
  let target := AssemblyOwnership.copyTarget 0 opened atCreate
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-copy"), ("id", .str id),
    ("wrote_owned", toJson (target == some 0)), ("wrote_replacement", toJson (target == some 1))
  ]).compress ++ "\n"

private def assemblyManifestOutputCorpus : String :=
  let target := AssemblyOwnership.copyTarget 0 1 1
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-manifest-output"),
    ("id", .str "after-validation"),
    ("wrote_owned", toJson (target == some 0)), ("wrote_replacement", toJson (target == some 1))
  ]).compress ++ "\n"

private def assemblyChecksumReadCorpus : String :=
  let target := AssemblyOwnership.copyTarget 0 0 1
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-checksum-read"),
    ("id", .str "replacement_during_validation"),
    ("uses_owned_assets", toJson (target == some 0))
  ]).compress ++ "\n"

private def assemblyCleanupCorpus : String :=
  let target := AssemblyOwnership.copyTarget 0 0 1
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-cleanup"),
    ("id", .str "replacement_after_recovery_check"),
    ("owned_retained", toJson (target != some 0)),
    ("replacement_retained", toJson (target != some 1))
  ]).compress ++ "\n"

private def stageCleanupCases : List (String × Nat × Nat) :=
  [("unchanged", 0, 0), ("replaced_after_child_removed", 0, 1),
   ("replaced_before_child_open", 1, 1)]

private def stageCleanupCorpus : String := String.join <| stageCleanupCases.map fun
    (id, atChild, observed) =>
  let draft := AssemblyOwnership.draftCleanupTarget 0 atChild true
  let (marker, directory) := if draft.isSome then
    AssemblyOwnership.stageCleanup 0 0 observed observed else (none, none)
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-stage-cleanup"),
    ("id", .str id), ("success", toJson (directory == some 0)),
    ("original_draft_retained", toJson (draft != some 0)),
    ("original_marker_retained", toJson (marker != some 0)),
    ("replacement_retained", toJson (marker != some 1 && directory != some 1))
  ]).compress ++ "\n"

private def stageCreationCases : List (String × Nat) :=
  [("replaced_before_open", 1), ("replaced_before_marker", 0), ("replaced_before_draft", 0)]

private def stageCreationCorpus : String := String.join <| stageCreationCases.map fun (id, opened) =>
  let target := AssemblyOwnership.copyTarget 0 opened 1
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "platform-assembly-stage-creation"),
    ("id", .str id), ("original_marked", toJson (target == some 0)),
    ("replacement_marked", toJson (target == some 1))
  ]).compress ++ "\n"

private def directoryRemovalCorpus : String :=
  let target := AssemblyOwnership.removalTarget 0 0 (some 0) (some 1)
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "stage-directory-removal"),
    ("id", .str "parent_replaced_after_name_check"),
    ("owned_removed", toJson (target == some 0)),
    ("replacement_retained", toJson (target != some 1))
  ]).compress ++ "\n"

private def stageParentLeaseCases : List (String × String × Nat) :=
  [("stage-parent-recovery", "parent_replaced_after_lock", 1),
   ("stage-parent-recovery", "parent_replaced_before_stage_inspection", 0),
   ("stage-parent-creation", "parent_replaced_before_stage_mkdir", 0)]

private def stageParentLeaseCorpus : String :=
  String.join <| stageParentLeaseCases.map fun (mode, id, observed) =>
    let target := StageParentLease.target 0 observed 1
    (Json.mkObj [
      ("schema", toJson (1 : Nat)), ("mode", .str mode), ("id", .str id),
      ("locked_target_selected", toJson (target == some 0)),
      ("replacement_preserved", toJson (target != some 1))
    ]).compress ++ "\n"

private def publicationParentCases : List (String × StagePublicationParents.Inputs) :=
  [("stage", { stageAtPathOwned := false }),
   ("output_parent", { stageAtPathOwned := false, outputAtPathOwned := false })]

private def publicationParentCorpus : String :=
  String.join <| publicationParentCases.map fun (id, input) =>
    let effect := StagePublicationParents.rename input
    (Json.mkObj [
      ("schema", toJson (1 : Nat)), ("mode", .str "stage-publication-parents"),
      ("id", .str id),
      ("replacement_retained", toJson (effect.all (·.fromOpenedStage))),
      ("approved_in_leased_parent", toJson
        (effect.any fun move => move.carriesApprovedDraft && move.intoLeasedParent)),
      ("accepted", toJson (StagePublicationParents.accepted input effect))
    ]).compress ++ "\n"

private def publicationCollisionCorpus : String :=
  let draft := AssemblyOwnership.draftCleanupTarget 0 1 true
  let result := AssemblyOwnership.afterPublicationCollision draft
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "publication-collision-recovery"),
    ("id", .str "collision_after_parent_move"),
    ("reports_collision", toJson (result == .collision)),
    ("reclaims_opened_stage", toJson (draft == some 0)),
    ("preserves_replacement", toJson (draft != some 1))
  ]).compress ++ "\n"

private def privateDraftRollbackCorpus : String := String.join <|
  [("restore_to_draft", false), ("preserve_occupied_draft", true)].map fun (id, occupied) =>
    let stage : PrivateDraftHandoff.Stage :=
      ⟨if occupied then .contender else .absent, .substitute⟩
    let restored := PrivateDraftHandoff.restore stage
    (Json.mkObj [
      ("schema", toJson (1 : Nat)), ("mode", .str "private-draft-rollback"),
      ("id", .str id), ("rollback_occupied", toJson occupied),
      ("retained_at_draft", toJson (restored.draft == .substitute)),
      ("retained_in_private_slot", toJson (restored.privateDraft == .substitute)),
      ("published", toJson ((PrivateDraftHandoff.publishChecked .substitute .substitute false).isSome))
    ]).compress ++ "\n"

private def privateDraftRecoveryCorpus : String := String.join <|
  [("approved", true, PrivateDraftHandoff.Draft.approved), ("foreign", true, .substitute),
   ("empty", false, .approved)].map fun (id, receipt, draft) =>
    (Json.mkObj [
      ("schema", toJson (1 : Nat)), ("mode", .str "private-draft-recovery"),
      ("id", .str id), ("reclaimed", toJson (PrivateDraftHandoff.reclaimAllowed ⟨.absent, draft⟩ receipt))
    ]).compress ++ "\n"

namespace CleanupRetry
open PrivateDraftHandoff

def cutName : Cut → String
  | .beforeDraft => "before_draft"
  | .afterDraft => "after_draft"
  | .afterMarker => "after_marker"
  | .complete => "complete"

structure Case where
  cut : Cut
  draft : Bool
  privateSlot : Bool

def Case.id (c : Case) : String :=
  cutName c.cut ++ (if c.draft then "_reuse_original" else "") ++
    (if c.privateSlot then "_reuse_private" else "")

-- Before the first removal the private name still belongs to the captured draft.
def cases : List Case :=
  [Cut.beforeDraft, .afterDraft, .afterMarker].flatMap fun cut =>
    [false, true].flatMap fun draft =>
      (if cut == .beforeDraft then [false] else [false, true]).map fun slot => ⟨cut, draft, slot⟩

def Case.initial (c : Case) : Remainder :=
  let occupy := fun (entries : Stage) => { entries with
    draft := if c.draft then .contender else entries.draft
    privateDraft := if c.privateSlot then .contender else entries.privateDraft }
  match attempt (.marked ⟨.absent, .approved⟩) c.cut with
  | .marked entries => .marked (occupy entries)
  | .unmarked entries => .unmarked (occupy entries)
  | .gone => .gone

def observation (result : Verdict × Remainder) : Json :=
  let (verdict, state) := result
  let entries := match state with
    | .marked entries | .unmarked entries => entries
    | .gone => vacant
  Json.mkObj [
    ("result", .str (match verdict with
      | .cleared => "cleared"
      | .unexpectedContents => "unexpected_contents"
      | .changedIdentity => "changed_identity")),
    ("stage", toJson (state != .gone)),
    ("marker", toJson (match state with | .marked _ => true | _ => false)),
    ("draft", toJson (entries.draft != .absent)),
    ("private", toJson (entries.privateDraft != .absent))
  ]

abbrev Attempt := Remainder → Verdict × Remainder

def attempts (run : Attempt) (c : Case) : Json :=
  let first := run c.initial
  .arr #[observation first, observation (run first.2)]

def corpus : String := String.join <| cases.map fun c =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("kind", .str "cleanup-retry"), ("id", .str c.id), ("cut", .str (cutName c.cut)),
    ("reuse_draft", toJson c.draft), ("reuse_private", toJson c.privateSlot),
    ("attempts", attempts retry c)
  ]).compress ++ "\n"

def variants : List (String × Attempt) := [
  ("unlinks_marker_before_validation", fun before =>
    match before with
    | .marked entries => (inspect before, if inspect before == .cleared then .gone else .unmarked entries)
    | _ => retry before),
  ("reuses_receipt_for_new_identity", fun before =>
    if inspect before == .changedIdentity then (.cleared, .gone) else retry before),
  ("accepts_unmarked_children", fun before =>
    match before with
    | .unmarked _ => (.cleared, .gone)
    | _ => retry before),
  ("checks_identity_before_inventory", fun before =>
    match before with
    | .marked ⟨.contender, _⟩ => (.changedIdentity, before)
    | _ => retry before)
]

end CleanupRetry

namespace ClaimReplay
open DraftClaim

structure Case where
  privateSlot : Bool
  replaced : Bool
  marker : Marker

def cases : List Case :=
  [false, true].flatMap fun privateSlot =>
    [false, true].flatMap fun replaced =>
      [Marker.missing, .invalid, .empty, .recorded 0, .recorded 1].map fun marker =>
        ⟨privateSlot, replaced, marker⟩

def markerName : Marker → String
  | .missing => "missing"
  | .invalid => "truncated"
  | .empty => "empty"
  | .recorded 0 => "original"
  | .recorded _ => "replacement"

def Case.id (c : Case) : String :=
  (if c.privateSlot then "private" else "draft") ++
    (if c.replaced then "_replaced_" else "_unchanged_") ++ markerName c.marker

def resultName : Verdict → String
  | .cleared => "cleared"
  | .unexpectedContents => "unexpected_contents"
  | .invalidMarker => "invalid_marker"
  | .missingReceipt => "missing_receipt"
  | .changedIdentity => "changed_identity"

abbrev Inspect := Option Nat → Marker → Nat → Bool → Verdict

def replay (check : Inspect) (c : Case) : Verdict × Verdict :=
  let observed := if c.replaced then 1 else 0
  let live := check (some 0) c.marker observed c.privateSlot
  -- Successful cleanup leaves no stage to inspect at the next entry.
  (live, if live == .cleared then .cleared else check none c.marker observed c.privateSlot)

def corpus : String := String.join <| cases.map fun c =>
  let (live, restart) := replay inspect c
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("kind", .str "draft-claim"), ("id", .str c.id), ("private", toJson c.privateSlot),
    ("replaced", toJson c.replaced), ("marker", .str (markerName c.marker)),
    ("live", .str (resultName live)), ("restart", .str (resultName restart))
  ]).compress ++ "\n"

def variants : List (String × Inspect) := [
  ("drops_live_claim", fun _ => inspect none),
  ("retains_claim_across_restart", fun _ => inspect (some 0)),
  ("accepts_empty_private_marker", fun claim marker child _ => inspect claim marker child false),
  ("checks_claim_before_marker", fun claim marker child slot =>
    if !AssemblyOwnership.allowsRecovery claim child then .changedIdentity
    else inspect claim marker child slot),
  ("treats_truncated_receipt_as_empty", fun claim marker =>
    inspect claim (if marker == .invalid then .empty else marker))
]

end ClaimReplay

namespace PublicationReplay
open PublicationCleanup PrivateDraftHandoff

structure Case where
  contender : Bool
  first : Cut
  second : Cut

-- Only inject a fault into an operation the attempt actually performs.
def cuts : Remainder → List Cut
  | .gone => [.complete]
  | .unmarked _ => [.complete, .afterMarker]
  | .marked entries =>
    [.complete, .afterMarker, .afterDraft] ++ (if entries == vacant then [] else [.beforeDraft])

def cases : List Case := [false, true].flatMap fun contender =>
  (cuts (afterRename contender).stage).flatMap fun first =>
    (cuts (finish contender first).2.stage).map fun second => ⟨contender, first, second⟩

def operation : Cut → String
  | .beforeDraft => "draft"
  | .afterDraft => "marker"
  | .afterMarker => "directory"
  | .complete => "none"

def Case.id (c : Case) : String :=
  (if c.contender then "collision" else "installed") ++ "_" ++
    operation c.first ++ "_" ++ operation c.second

abbrev Observation := Result × PublicationCleanup.State

def replay (c : Case) (publish := finish) (restart := reenter) : List Observation :=
  let first := publish c.contender c.first
  let second := restart first.2 c.second
  [first, second, restart second.2 .complete]

def observation (obs : Observation) : Json :=
  let (result, state) := obs
  Json.mkObj [
    ("result", .str (match result with
      | .published => "published" | .occupied => "occupied" | .cleanupFailed _ => "cleanup_failed")),
    ("collision_context", toJson (result == .cleanupFailed true)),
    ("output", .str (match state.output with
      | .absent => "absent" | .installed => "installed" | .contender => "contender")),
    ("stage", .str (match state.stage with
      | .gone => "absent" | .unmarked _ => "empty"
      | .marked entries => if entries == vacant then "marked" else "private"))
  ]

def corpus : String := String.join <| cases.map fun c =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("kind", .str "publication-cleanup"), ("id", .str c.id),
    ("contender", toJson c.contender),
    ("faults", toJson [operation c.first, operation c.second, operation .complete]),
    ("attempts", .arr ((replay c).map observation).toArray)
  ]).compress ++ "\n"

-- Compare the same observations used in the filesystem replay.
def variants : List (String × (Case → List Observation)) := [
  ("reports_rename_success_before_cleanup", fun c =>
    replay c (publish := fun contender cut =>
      let (result, state) := finish contender cut
      (if contender then result else .published, state))),
  ("drops_original_collision", fun c =>
    replay c (publish := fun contender cut =>
      let (result, state) := finish contender cut
      (if result == .cleanupFailed true then .cleanupFailed false else result, state))),
  ("checks_destination_before_cleanup", fun c =>
    replay c (restart := fun state _ => (.occupied, state))),
  ("rolls_back_published_output_on_cleanup_error", fun c =>
    replay c (publish := fun contender cut =>
      let (result, state) := finish contender cut
      (result, if result == .cleanupFailed false then { state with output := .absent } else state))),
  ("overwrites_the_winner_on_retry", fun c =>
    replay c (restart := fun state cut =>
      let (result, next) := reenter state cut
      if result == .occupied then (.published, { next with output := .installed }) else (result, next)))
]

end PublicationReplay

namespace LegacyReplay
open LegacyChecksum

structure Case where
  layout : String
  initial : Nested
  occupied : Bool
  badOuter : Bool := false
  cuts : List Cut := []

def cases : List Case := [false, true].flatMap fun occupied =>
  let simple : List (String × Nested) := [
    ("empty", .empty), ("marker", .marker), ("payload", .payload), ("unmarked", .unmarked),
    ("nonempty_marker", .invalid), ("linked_marker", .invalid), ("linked_payload", .invalid),
    ("payload_directory", .invalid), ("extra", .invalid)]
  let exits : List (List Cut) := [[.payload], [.marker], [.directory],
    [.payload, .marker], [.payload, .directory], [.marker, .directory],
    [.payload, .marker, .directory]]
  (simple.map fun (layout, initial) => { layout := layout, initial, occupied }) ++ [
    { layout := "payload", initial := .payload, occupied, badOuter := true },
    { layout := "unmarked", initial := .unmarked, occupied, badOuter := true }] ++
    exits.map fun cuts => { layout := "payload", initial := .payload, occupied, cuts }

def operation : Cut → String
  | .payload => "payload" | .marker => "marker" | .directory => "directory" | .finish => "none"

def Case.id (c : Case) : String :=
  "legacy_" ++ c.layout ++ (if c.badOuter then "_bad_outer" else "") ++
    String.join (c.cuts.map fun cut => "_after_" ++ operation cut) ++
    (if c.occupied then "_occupied" else "_free")

def observation (c : Case) (result : Result) (next : Nested) : Json :=
  let output := if c.occupied then AssemblyRecovery.Output.contender else .absent
  let final := resolve result output
  let label := match result with
    | .badOuter => "bad_outer" | .missingMarker => "missing_marker" | .badEntry => "bad_entry"
    | .interrupted => "interrupted" | .cleared => if c.occupied then "occupied" else "assembled"
  let stage := if result == .cleared then "cleared" else if next == c.initial then "original"
    else match next with
      | .marker => "marker" | .empty => "empty" | .absent => "absent"
      | _ => "unexpected"
  Json.mkObj [("result", .str label), ("stage", .str stage),
    ("output", .str (match (final.map (·.2.output)).getD output with
      | .absent => "absent" | .contender => "contender" | .installed => "installed"))]

def replay (run : Attempt) (c : Case) : List Json :=
  let rec loop (n : Nested) : List Cut → List Json
    | [] => []
    | cut :: rest =>
      let (result, next) := run c.badOuter n cut
      Json.mkObj [("cut", .str (operation cut)), ("expected", observation c result next)] ::
        loop next rest
  loop c.initial (c.cuts ++ [.finish])

def corpus : String := String.join <| cases.map fun c =>
  (Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str (if c.cuts.isEmpty then "strict" else "internal-fixture")),
    ("kind", .str "legacy-checksum"), ("id", .str c.id), ("layout", .str c.layout),
    ("occupied", toJson c.occupied), ("bad_outer", toJson c.badOuter),
    ("attempts", .arr (replay attempt c).toArray)
  ]).compress ++ "\n"

def variants : List (String × Attempt) := [
  ("unlinks_checksum_marker_first", fun bad n cut =>
    if !bad && n == .payload && cut == .marker then (.interrupted, .unmarked)
    else attempt bad n cut),
  ("accepts_unmarked_checksum", fun bad n cut =>
    attempt bad (if n == .unmarked then .payload else n) cut),
  ("accepts_malformed_checksum", fun bad n cut =>
    attempt bad (if n == .invalid then .payload else n) cut),
  ("checks_inner_stage_first", fun bad n cut =>
    if n == .unmarked then attempt false n cut else attempt bad n cut)
]

private def inventoryName : Nested → String
  | .absent => "Absent" | .empty => "Empty" | .marker => "Marker"
  | .payload => "Partial" | .unmarked => "Unmarked" | .invalid => "Invalid"

private def cutName : Cut → String
  | .payload => "AfterPayload" | .marker => "AfterMarker"
  | .directory => "AfterDirectory" | .finish => "Finish"

-- An exit puts the next holder back at Inspect with the on-disk remainder.
private def phaseName : Result → String
  | .badOuter => "BadOuter" | .missingMarker => "MissingMarker" | .badEntry => "BadEntry"
  | .interrupted => "Inspect" | .cleared => "Cleared"

private def quint : String :=
  let inventories : List Nested := [.absent, .empty, .marker, .payload, .unmarked, .invalid]
  let cuts : List Cut := [.payload, .marker, .directory, .finish]
  let rows := [false, true].flatMap fun bad => inventories.flatMap fun n => cuts.map fun cut =>
    let (result, next) := attempt bad n cut
    s!"    ({bad}, {inventoryName n}, {cutName cut}, {phaseName result}, {inventoryName next})"
  String.intercalate "\n" [
    "// Generated by generate_release_artifact_handoff --output-legacy.",
    "module ReleaseLegacyChecksumCases {",
    "  import ReleaseLegacyChecksum.* from \"./release_legacy_checksum\"",
    "  type Stop = AfterPayload | AfterMarker | AfterDirectory | Finish",
    "  pure val outcomes: List[(bool, Nested, Stop, Phase, Nested)] = [",
    String.intercalate ",\n" rows, "  ]", "}", ""]

def quintFile (path : System.FilePath) (write : Bool) : IO UInt32 := do
  if write then IO.FS.writeFile path quint
  else if (← IO.FS.readFile path) != quint then
    IO.eprintln s!"stale legacy checksum cases: {path}"
    return 1
  return 0

end LegacyReplay

private def corpus : String :=
  selectionCorpus ++ receiptCorpus ++ manifestCorpus ++ assemblyCorpus ++ recoveryCorpus ++
    assemblyInputCorpus ++ assemblyOwnershipCorpus ++ assemblyCopyCorpus ++
    assemblyManifestOutputCorpus ++ assemblyChecksumReadCorpus ++ assemblyCleanupCorpus ++
    stageCleanupCorpus ++ stageCreationCorpus ++ directoryRemovalCorpus ++ stageParentLeaseCorpus ++
    publicationParentCorpus ++ publicationCollisionCorpus ++
    privateDraftRollbackCorpus ++ privateDraftRecoveryCorpus ++ CleanupRetry.corpus ++
    ClaimReplay.corpus ++ PublicationReplay.corpus ++ RetryLease.corpus ++ LegacyReplay.corpus

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check-quint", dir] => RecoveryITF.check dir
  | ["--check-graph", path] => RecoveryITF.graphFile path false
  | ["--output-graph", path] => RecoveryITF.graphFile path true
  | ["--check-legacy", path] => LegacyReplay.quintFile path false
  | ["--output-legacy", path] => LegacyReplay.quintFile path true
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release artifact handoff corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let some (id, _) := fixtures.find? (fun (_, events) =>
        (replay true false {} events).any (fun row => (row.getObjValAs? String "result").toOption == some "conflict") &&
          !(replay false false {} events).any (fun row => (row.getObjValAs? String "result").toOption == some "conflict")) | do
      IO.eprintln "missed release artifact handoff variant: reuse_artifact_names"
      return 2
    IO.println s!"reuse_artifact_names: {id}"
    let some (id, _) := fixtures.find? (fun (_, events) =>
        replay false true {} events != replay false false {} events) | do
      IO.eprintln "missed release artifact handoff variant: select_by_consumer_attempt"
      return 2
    IO.println s!"select_by_consumer_attempt: {id}"
    let some (id, _, _) := receiptCases.find? (fun (_, receipt, downloaded) =>
        downloaded = some .otherWithManifest &&
          ValidatedArchive.check receipt downloaded = .digestError &&
          ValidatedArchive.check receipt downloaded false = .accepted) | do
      IO.eprintln "missed release artifact handoff variant: trusts_embedded_manifest_alone"
      return 2
    IO.println s!"trusts_embedded_manifest_alone: {id}"
    let some fixture := manifestFixtures.find? (fun fixture =>
        observeManifest fixture == .manifestMismatch && observeManifest fixture false == .accepted) | do
      IO.eprintln "missed release artifact handoff variant: trusts_only_consumer_checksums"
      return 2
    IO.println s!"trusts_only_consumer_checksums: {fixture.id}"
    let some (id, _) := assemblyCases.find? (fun (_, input) =>
        PlatformAssembly.assembled input = .rejectedInventory &&
          PlatformAssembly.legacyAssembles input) | do
      IO.eprintln "missed release artifact handoff variant: overlays_platform_archives"
      return 2
    IO.println s!"overlays_platform_archives: {id}"
    let some (cutName, _) := recoveryCuts.find? (fun (_, cut) =>
        let exited := AssemblyRecovery.afterExit cut
        cut = .duringCopy && exited.stage != (AssemblyRecovery.retry exited).2.stage) | do
      IO.eprintln "missed release artifact handoff variant: leaves_abandoned_draft"
      return 2
    IO.println s!"leaves_abandoned_draft: {cutName}"
    if AssemblyRecovery.offerPublication .contender == AssemblyRecovery.offerPublication .contender false then
      IO.eprintln "missed release artifact handoff variant: replaces_late_destination"
      return 2
    IO.println "replaces_late_destination: empty_contender_before_install"
    let some (id, _) := assemblyInputCases.find? (fun (_, opened) =>
        AssemblyInputOpen.accepts (.regular 0) opened false &&
          !AssemblyInputOpen.accepts (.regular 0) opened) | do
      IO.eprintln "missed release artifact handoff variant: copies_unchecked_input"
      return 2
    IO.println s!"copies_unchecked_input: {id}"
    for cut in ["before-rename", "after-rename"] do
      let some (_, beforeRename, afterRename) := assemblyOwnershipCases.find? (fun (id, _, _) => id == cut) | do
        IO.eprintln s!"missing release assembly ownership case: {cut}"
        return 2
      unless AssemblyOwnership.acceptsPublication 0 beforeRename afterRename false &&
          !AssemblyOwnership.acceptsPublication 0 beforeRename afterRename do
        IO.eprintln s!"missed release assembly publication substitute: {cut}"
        return 2
      IO.println s!"publishes_substituted_draft: {cut}"
    if AssemblyOwnership.allowsRecovery (some 0) 1 ||
        !AssemblyOwnership.allowsRecovery (some 0) 1 false then
      IO.eprintln "missed release assembly variant: reclaims_substituted_draft"
      return 2
    IO.println "reclaims_substituted_draft: before-rename"
    let some (copyCut, _, _) := assemblyCopyCases.find? (fun (_, opened, atCreate) =>
        AssemblyOwnership.copyTarget 0 opened atCreate == some 0 &&
        AssemblyOwnership.copyTarget 0 opened atCreate false == some 1) | do
      IO.eprintln "missed release assembly variant: creates_child_by_reopened_path"
      return 2
    IO.println s!"creates_child_by_reopened_path: {copyCut}"
    let some (stageCut, _, _) := stageCleanupCases.find? (fun (_, atChild, observed) =>
        atChild == 0 && AssemblyOwnership.stageCleanup 0 0 observed observed == (some 0, none) &&
        AssemblyOwnership.stageCleanup 0 0 observed observed false == (some 1, some 1)) | do
      IO.eprintln "missed release assembly variant: removes_replaced_stage_marker"
      return 2
    IO.println s!"removes_replaced_stage_marker: {stageCut}"
    let some (creationCut, _) := stageCreationCases.find? (fun (_, opened) =>
        AssemblyOwnership.copyTarget 0 opened 1 == some 0 &&
        AssemblyOwnership.copyTarget 0 opened 1 false == some 1) | do
      IO.eprintln "missed release assembly variant: creates_marker_in_replacement_stage"
      return 2
    IO.println s!"creates_marker_in_replacement_stage: {creationCut}"
    if AssemblyOwnership.removalTarget 0 0 (some 0) (some 1) != some 0 ||
        AssemblyOwnership.removalTarget 0 0 (some 0) (some 1) false != some 1 then
      IO.eprintln "missed stage cleanup variant: reopens_parent_for_removal"
      return 2
    IO.println "reopens_parent_for_removal: parent_replaced_after_name_check"
    let some (_, parentCut, _) := stageParentLeaseCases.find? (fun (_, _, observed) =>
        StageParentLease.target 0 observed 1 == some 0 &&
        StageParentLease.target 0 observed 1 false == some 1) | do
      IO.eprintln "missed stage variant: uses_replacement_parent_with_stale_lease"
      return 2
    IO.println s!"uses_replacement_parent_with_stale_lease: {parentCut}"
    let some (moveCut, _) := publicationParentCases.find? (fun (_, input) =>
        StagePublicationParents.rename input == some ⟨true, true, true⟩ &&
        StagePublicationParents.rename input false false == some ⟨false, false, false⟩) | do
      IO.eprintln "missed publication variant: renames_by_reopened_parent_paths"
      return 2
    IO.println s!"renames_by_reopened_parent_paths: {moveCut}"
    if AssemblyOwnership.afterPublicationCollision (AssemblyOwnership.draftCleanupTarget 0 1 true) !=
        .collision ||
        AssemblyOwnership.afterPublicationCollision (AssemblyOwnership.draftCleanupTarget 0 1 true false) !=
          .cleanupFailed then
      IO.eprintln "missed recovery variant: masks_collision_with_reopened_draft"
      return 2
    IO.println "masks_collision_with_reopened_draft: collision_after_parent_move"
    if (PrivateDraftHandoff.publishChecked .substitute .substitute false).isSome ||
        PrivateDraftHandoff.publishChecked .approved .substitute false != some .substitute then
      IO.eprintln "missed handoff variant: installs_a_draft_without_checking_its_private_name"
      return 2
    if PrivateDraftHandoff.reclaimAllowed ⟨.absent, .approved⟩ false ||
        !PrivateDraftHandoff.reclaimAllowed ⟨.absent, .approved⟩ true then
      IO.eprintln "missed handoff variant: reclaims_private_name_without_receipt"
      return 2
    IO.println "installs_a_draft_without_checking_its_private_name: restore_to_draft"
    IO.println "reclaims_private_name_without_receipt: empty"
    for (name, broken) in CleanupRetry.variants do
      let some c := CleanupRetry.cases.find? (fun c =>
        CleanupRetry.attempts broken c != CleanupRetry.attempts PrivateDraftHandoff.retry c) | do
        IO.eprintln s!"missed cleanup retry variant: {name}"
        return 2
      IO.println s!"{name}: {c.id}"
    for (name, broken) in ClaimReplay.variants do
      let some c := ClaimReplay.cases.find? (fun c =>
        ClaimReplay.replay broken c != ClaimReplay.replay DraftClaim.inspect c) | do
        IO.eprintln s!"missed draft claim variant: {name}"
        return 2
      IO.println s!"{name}: {c.id}"
    for (name, broken) in PublicationReplay.variants do
      let some c := PublicationReplay.cases.find? (fun c =>
        (broken c).map PublicationReplay.observation !=
          (PublicationReplay.replay c).map PublicationReplay.observation) | do
        IO.eprintln s!"missed publication cleanup variant: {name}"
        return 2
      IO.println s!"{name}: {c.id}"
    for (name, broken) in RetryLease.variants do
      let some c := RetryLease.cases.find? (fun c => c.attempts.any (fun s =>
          RetryLease.observation s != broken s)) | do
        IO.eprintln s!"missed assembly lease variant: {name}"
        return 2
      IO.println s!"{name}: {c.id}"
    for (name, broken) in LegacyReplay.variants do
      let some c := LegacyReplay.cases.find? (fun c =>
          LegacyReplay.replay broken c != LegacyReplay.replay LegacyChecksum.attempt c) | do
        IO.eprintln s!"missed legacy checksum variant: {name}"
        return 2
      IO.println s!"{name}: {c.id}"
    RecoveryITF.sensitivity
  | _ =>
    IO.eprintln ("usage: generate_release_artifact_handoff --output PATH | --check PATH | " ++
      "--check-quint DIR | --check-graph PATH | --output-graph PATH | " ++
      "--check-legacy PATH | --output-legacy PATH | --sensitivity")
    return 2

end ReleaseOracle.Cli.ReleaseArtifactHandoffAuditMain

def main := ReleaseOracle.Cli.ReleaseArtifactHandoffAuditMain.main
