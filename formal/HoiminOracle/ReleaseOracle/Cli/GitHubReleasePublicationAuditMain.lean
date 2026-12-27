import ReleaseOracle.GitHubReleasePublicationModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.GitHubReleasePublicationAuditMain

open ReleaseOracle.GitHubReleasePublication

private def assetCount : Nat := 3

private structure Fixture where
  id : String
  initial : Release assetCount
  jobs : List (Job assetCount)

private def normal : Job assetCount := {
  create := .acknowledged, upload := fun _ => .acknowledged, lookupId := true, publish := .acknowledged
}

private def populatedDraft : Release assetCount :=
  .draft ⟨fun name => ([.previous, .starter, .missing] : List Asset)[name.val]?.getD .missing, true⟩

private def publishedRelease : Release assetCount := .published ⟨fun _ => .verified, true⟩

private def completeDraft : Release assetCount := .draft ⟨fun _ => .verified, true⟩

private def fixtures : List Fixture := [
  ⟨"fresh_release", .missing, [normal]⟩,
  ⟨"unverified_local_file_appears_after_verification", .missing,
    [{ normal with unverifiedLocalAsset := true }]⟩,
  ⟨"asset_changes_after_verification_and_is_published", .missing,
    [{ normal with changedAfterVerification := fun name => name.val == 0 }, normal]⟩,
  ⟨"manifest_changes_after_verification", .missing,
    [{ normal with changedAfterVerification := fun name => name.val == 2 }, normal]⟩,
  ⟨"draft_asset_listing_unavailable_then_retry", .missing,
    [{ normal with assetListingAvailable := false }, normal]⟩,
  ⟨"create_rejected", .missing, [{ normal with create := .rejected }]⟩,
  ⟨"create_reply_lost", .missing, [{ normal with create := .appliedWithoutReply }, normal]⟩,
  ⟨"clobber_loses_previous_asset", populatedDraft, [
    { normal with upload := fun name =>
      ([.removedThenFailed, .unchanged, .acknowledged] : List Upload)[name.val]?.getD .unchanged }, normal]⟩,
  ⟨"starter_asset", .missing, [
    { normal with upload := fun name => if name.val = 0 then .leftStarter else .acknowledged }, normal]⟩,
  ⟨"upload_reply_lost", .missing, [
    { normal with upload := fun name => if name.val = 0 then .storedWithoutReply else .acknowledged }, normal]⟩,
  ⟨"created_release_listing_unavailable", .missing,
    [{ normal with lookupId := false, createdListing := .unavailable }, normal]⟩,
  ⟨"publish_rejected", .missing, [{ normal with publish := .rejected }, normal]⟩,
  ⟨"publish_reply_lost", .missing, [{ normal with publish := .appliedWithoutReply }, normal]⟩,
  ⟨"acknowledged_publish_listing_unavailable_then_retry", .missing,
    [{ normal with publishedListing := .unavailable }, normal]⟩,
  ⟨"acknowledged_publish_listing_mismatches_then_retry", .missing,
    [{ normal with publishedListing := .mismatching }, normal]⟩,
  ⟨"acknowledged_publish_status_unavailable_then_retry", .missing,
    [{ normal with publishStatusAvailable := false }, normal]⟩,
  ⟨"acknowledged_publish_wrong_id", .missing, [{ normal with publishedStatus := .wrongId }]⟩,
  ⟨"acknowledged_publish_wrong_tag", .missing, [{ normal with publishedStatus := .wrongTag }]⟩,
  ⟨"acknowledged_publish_malformed_status", .missing, [{ normal with publishedStatus := .malformed }]⟩,
  ⟨"acknowledged_publish_stale_draft_observation", .missing,
    [{ normal with publishedStatus := .staleDraft }, normal]⟩,
  ⟨"acknowledged_publish_returns_prerelease", .missing,
    [{ normal with publishedStatus := .prerelease }]⟩,
  ⟨"lost_publish_reply_returns_prerelease", .missing,
    [{ normal with publish := .appliedWithoutReply, publishedStatus := .prerelease }, normal]⟩,
  ⟨"lost_reply_and_publication_lookup_unavailable_then_retry", .missing,
    [{ normal with publish := .appliedWithoutReply, publishStatusAvailable := false }, normal]⟩,
  ⟨"lost_reply_and_listing_mismatch_then_retry", .missing,
    [{ normal with publish := .appliedWithoutReply, publishedListing := .mismatching }, normal]⟩,
  ⟨"published_listing_unavailable_then_retry", publishedRelease,
    [{ normal with publishedListing := .unavailable }, normal]⟩,
  ⟨"published_release_id_invalid_then_retry", publishedRelease,
    [{ normal with lookupId := false, initialListing := .malformed }, normal]⟩,
  ⟨"published_release_retagged_after_inventory", publishedRelease,
    [{ normal with publishedStatus := .wrongTag }]⟩,
  ⟨"published_release_read_returns_other_id", publishedRelease,
    [{ normal with publishedStatus := .wrongId }]⟩,
  ⟨"published_release_read_returns_draft", publishedRelease,
    [{ normal with publishedStatus := .staleDraft }]⟩,
  ⟨"published_release_read_returns_malformed_status", publishedRelease,
    [{ normal with publishedStatus := .malformed }]⟩,
  ⟨"published_release_read_unavailable_then_retry", publishedRelease,
    [{ normal with publishStatusAvailable := false }, normal]⟩,
  ⟨"published_release_is_prerelease", publishedRelease,
    [{ normal with publishedStatus := .prerelease }]⟩,
  ⟨"published_release_has_no_prerelease_flag", publishedRelease,
    [{ normal with publishedStatus := .missingPrerelease }]⟩,
  ⟨"published_release_has_numeric_prerelease_flag", publishedRelease,
    [{ normal with publishedStatus := .malformedPrerelease }]⟩,
  ⟨"published_response_disagrees_with_matching_asset_listing", publishedRelease,
    [{ normal with publishedAssets := .mismatching }, normal]⟩,
  ⟨"acknowledged_publish_response_has_incomplete_assets", completeDraft,
    [{ normal with publishedAssets := .incomplete }, normal]⟩,
  ⟨"lost_publish_reply_response_omits_assets", completeDraft,
    [{ normal with publish := .appliedWithoutReply, publishedAssets := .missing }, normal]⟩,
  ⟨"published_response_has_malformed_assets", publishedRelease,
    [{ normal with publishedAssets := .malformed }]⟩,
  ⟨"published_response_has_duplicate_asset", publishedRelease,
    [{ normal with publishedAssets := .duplicate }]⟩,
  ⟨"published_response_reuses_asset_id_then_retry", publishedRelease,
    [{ normal with publishedAssets := .duplicateId }, normal]⟩,
  ⟨"published_listing_reuses_asset_id_across_pages_then_retry", publishedRelease,
    [{ normal with publishedListing := .duplicateId }, normal]⟩,
  ⟨"published_response_has_starter_asset", publishedRelease,
    [{ normal with publishedAssets := .starter }]⟩,
  ⟨"already_published_with_missing_asset", .published
    ⟨fun name => if name.val = 1 then .missing else .verified, true⟩, [normal]⟩,
  ⟨"already_published_with_different_manifest", .published
    ⟨fun name => if name.val = 2 then .previous else .verified, true⟩, [normal]⟩,
  ⟨"verified_asset_is_preserved_when_repair_fails",
    .draft ⟨fun name => ([.verified, .starter, .missing] : List Asset)[name.val]?.getD .missing, true⟩, [
    { normal with upload := fun name =>
      ([.removedThenFailed, .unchanged, .acknowledged] : List Upload)[name.val]?.getD .unchanged }, normal]⟩,
  ⟨"complete_draft_publishes_without_upload", completeDraft,
    [{ normal with upload := fun _ => .removedThenFailed, assetListingAvailable := false }]⟩,
  ⟨"changed_digest_in_final_draft_snapshot_then_retry", completeDraft,
    [{ normal with finalDraftAssets := .mismatching }, normal]⟩,
  ⟨"changed_digest_in_final_snapshot_after_repair", populatedDraft,
    [{ normal with finalDraftAssets := .mismatching }]⟩,
  ⟨"missing_asset_in_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .incomplete }]⟩,
  ⟨"missing_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .missing }]⟩,
  ⟨"malformed_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .malformed }]⟩,
  ⟨"duplicate_asset_in_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .duplicate }]⟩,
  ⟨"duplicate_asset_id_in_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .duplicateId }, normal]⟩,
  ⟨"starter_asset_in_final_draft_snapshot", completeDraft,
    [{ normal with finalDraftAssets := .starter }]⟩,
  ⟨"unavailable_preflight_blocks_repair", populatedDraft,
    [{ normal with preflightListing := .unavailable }, normal]⟩,
  ⟨"malformed_preflight_blocks_repair", populatedDraft,
    [{ normal with preflightListing := .malformed }, normal]⟩,
  ⟨"duplicate_asset_id_blocks_repair", populatedDraft,
    [{ normal with preflightListing := .duplicateId }, normal]⟩,
  ⟨"empty_preflight_pages_block_repair", populatedDraft,
    [{ normal with preflightListing := .noPages }, normal]⟩,
  ⟨"lost_upload_reply_and_unavailable_listing_then_retry", .missing,
    [{ normal with upload := fun _ => .storedWithoutReply, assetListingAvailable := false }, normal]⟩,
  ⟨"lost_upload_reply_with_incomplete_inventory", .missing, [
    { normal with upload := fun name =>
      ([.storedWithoutReply, .unchanged, .acknowledged] : List Upload)[name.val]?.getD .unchanged }, normal]⟩,
  ⟨"initial_inventory_failure_blocks_create", .missing,
    [{ normal with initialListing := .unavailable }, normal]⟩,
  ⟨"duplicate_tag_across_inventory_pages_blocks_upload", populatedDraft,
    [{ normal with initialListing := .duplicate }]⟩,
  ⟨"lost_create_reply_and_uncertain_listing", .missing,
    [{ normal with create := .appliedWithoutReply, createdListing := .unavailable }, normal]⟩,
  ⟨"invalid_confirmation_after_create_blocks_upload", .missing,
    [{ normal with createdListing := .malformed }, normal]⟩
]

private def uploadName : Upload → String
  | .unchanged => "unchanged"
  | .removedThenFailed => "removed_then_failed"
  | .leftStarter => "left_starter"
  | .storedWithoutReply => "stored_without_reply"
  | .acknowledged => "acknowledged"

private def replyName : Reply → String
  | .rejected => "rejected"
  | .appliedWithoutReply => "applied_without_reply"
  | .acknowledged => "acknowledged"

private def assetName : Asset → String
  | .missing => "missing"
  | .previous => "previous"
  | .starter => "starter"
  | .verified => "verified"
  | .changed => "changed"

private def commandName : Command → String
  | .inspect => "inspect"
  | .createDraft => "create"
  | .upload => "upload"
  | .lookupId => "lookup_id"
  | .inspectDraftAssets => "inspect_draft_assets"
  | .publish => "publish"
  | .confirmPublication => "confirm_publication"
  | .inspectPublishedAssets => "inspect_published_assets"
  | .planDraftUpload => "plan_draft_upload"
  | .inspectAfterCreate => "inspect_after_create"

private def listingName : PublishedListing → String
  | .current => "current"
  | .unavailable => "unavailable"
  | .mismatching => "mismatching"
  | .duplicateId => "duplicate_id"

private def publishedStatusName : PublishedStatus → String
  | .current => "current" | .wrongId => "wrong_id" | .wrongTag => "wrong_tag"
  | .malformed => "malformed" | .staleDraft => "stale_draft"
  | .prerelease => "prerelease" | .missingPrerelease => "missing_prerelease"
  | .malformedPrerelease => "malformed_prerelease"

private def preflightName : DraftListing → String
  | .current => "current"
  | .unavailable => "unavailable"
  | .malformed => "malformed"
  | .duplicateId => "duplicate_id"
  | .noPages => "no_pages"

private def releaseListingName : ReleaseListing → String
  | .current => "current"
  | .unavailable => "unavailable"
  | .malformed => "malformed"
  | .duplicate => "duplicate"

private def snapshotName : AssetSnapshot → String
  | .current => "current" | .mismatching => "mismatching" | .incomplete => "incomplete"
  | .missing => "missing" | .malformed => "malformed" | .duplicate => "duplicate"
  | .starter => "starter"
  | .duplicateId => "duplicate_id"

private def jobJson (job : Job assetCount) : Lean.Json := Lean.Json.mkObj [
  ("create", .str (replyName job.create)),
  ("upload", Lean.toJson ((List.finRange assetCount).map (uploadName ∘ job.upload))),
  ("changed_assets", Lean.toJson (((List.finRange assetCount).filter job.changedAfterVerification).map Fin.val)),
  ("lookup_id", Lean.toJson job.lookupId), ("publish", .str (replyName job.publish)),
  ("asset_listing_available", Lean.toJson job.assetListingAvailable),
  ("unverified_local_asset", Lean.toJson job.unverifiedLocalAsset),
  ("publish_status_available", Lean.toJson job.publishStatusAvailable),
  ("published_status", .str (publishedStatusName job.publishedStatus)),
  ("published_listing", .str (listingName job.publishedListing)),
  ("published_assets", .str (snapshotName job.publishedAssets)),
  ("preflight_listing", .str (preflightName job.preflightListing)),
  ("final_draft_assets", .str (snapshotName job.finalDraftAssets)),
  ("initial_listing", .str (releaseListingName job.initialListing)),
  ("created_listing", .str (releaseListingName job.createdListing))]

private def releaseJson (release : Release assetCount) : Lean.Json :=
  let (phase, assets) := match release with
    | .missing => ("missing", emptyAssets assetCount)
    | .draft assets => ("draft", assets)
    | .published assets => ("published", assets)
  Lean.Json.mkObj [("phase", .str phase),
    ("assets", Lean.toJson ((List.finRange assetCount).map (assetName ∘ assets.required))),
    ("extra_asset", Lean.toJson assets.extraAsset)]

private def replay (step : Release assetCount → Job assetCount → Result assetCount)
    (release : Release assetCount) : List (Job assetCount) → List Lean.Json
  | [] => []
  | job :: jobs =>
    let result := step release job
    Lean.Json.mkObj [("release", releaseJson result.release),
      ("succeeded", Lean.toJson result.succeeded), ("calls", Lean.toJson (result.calls.map commandName))] ::
      replay step result.release jobs

private def unchecked (release : Release assetCount) (job : Job assetCount) : Result assetCount :=
  run release job

private def uploadDirectory (step : Release assetCount → Job assetCount → Result assetCount)
    (release : Release assetCount) (job : Job assetCount) : Result assetCount :=
  let result := step release job
  if job.unverifiedLocalAsset && result.calls.contains .upload then
    let modified := match result.release with
      | .missing => .missing
      | .draft assets => .draft { assets with extraAsset := true }
      | .published assets => .published { assets with extraAsset := true }
    { result with release := modified }
  else result

private def publicationCorpus : String := String.join (fixtures.map fun fixture => (Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
  ("initial", releaseJson fixture.initial), ("jobs", .arr (fixture.jobs.map jobJson).toArray),
  ("without_draft_asset_check", .arr (replay (uploadDirectory unchecked) fixture.initial fixture.jobs).toArray),
  ("expected", .arr (replay (fun release job => reconciled release job) fixture.initial fixture.jobs).toArray)]).compress ++ "\n")

private def uploadIdentityCorpus : String := String.join <|
  ([("selected_release_available", some 42, [42]), ("tag_reassigned", some 99, [99]),
    ("tag_reassigned_selected_release_still_exists", some 99, [42, 99]),
    ("tag_lookup_unavailable", none, [42])] : List (String × Option Nat × List Nat)).map
  fun (id, tag, live) => (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "upload-identity"), ("id", .str id),
    ("selected", Lean.toJson (42 : Nat)), ("tag_target", Lean.toJson tag),
    ("live", Lean.toJson live), ("expected", Lean.toJson (UploadIdentity.transportTarget 42 tag live)),
    ("by_tag", Lean.toJson (UploadIdentity.transportTarget 42 tag live true))
  ]).compress ++ "\n"

private def observationName : DraftWriteGuard.Observation → String
  | .expected => "expected" | .wrongTag => "wrong_tag" | .wrongId => "wrong_id"
  | .alreadyPublished => "already_published" | .unavailable => "unavailable"
  | .malformed => "malformed"
  | .prerelease => "prerelease" | .missingPrerelease => "missing_prerelease"
  | .malformedPrerelease => "malformed_prerelease"

private def mutationName : DraftWriteGuard.Mutation → String
  | .delete => "DELETE" | .upload => "POST" | .publish => "PATCH"

private def draftStatusCases : List
    (String × List DraftWriteGuard.Mutation × List DraftWriteGuard.Observation) := [
    ("matching_draft_before_each_replacement_write", [.delete, .upload, .publish], [.expected, .expected, .expected]),
    ("retagged_before_publish", [.publish], [.wrongTag]),
    ("publication_before_upload", [.upload, .publish], [.alreadyPublished, .expected]),
    ("retagged_between_delete_and_upload", [.delete, .upload, .publish], [.expected, .wrongTag, .expected]),
    ("published_between_delete_and_upload", [.delete, .upload, .publish], [.expected, .alreadyPublished, .expected]),
    ("wrong_identity_between_upload_and_publish", [.upload, .publish], [.expected, .wrongId]),
    ("unavailable_observation_after_upload", [.upload, .publish], [.expected, .unavailable]),
    ("malformed_draft_before_delete", [.delete, .upload, .publish], [.malformed, .expected, .expected]),
    ("matching_draft_across_two_assets", [.upload, .delete, .upload, .publish],
      [.expected, .expected, .expected, .expected]),
    ("retagged_before_replacing_second_asset", [.upload, .delete, .upload, .publish],
      [.expected, .wrongTag, .expected, .expected]),
    ("published_after_deleting_second_asset", [.upload, .delete, .upload, .publish],
      [.expected, .expected, .alreadyPublished, .expected]),
    ("prerelease_between_delete_and_upload", [.delete, .upload, .publish],
      [.expected, .prerelease, .expected]),
    ("prerelease_before_publish", [.publish], [.prerelease]),
    ("missing_prerelease_before_upload", [.upload, .publish], [.missingPrerelease, .expected]),
    ("numeric_prerelease_before_delete", [.delete, .upload, .publish],
      [.malformedPrerelease, .expected, .expected])
  ]

private def observedTagCommit (scenario : String) : Option Nat :=
  match scenario with
  | "current" | "annotated" => some 1
  | "moved" => some 2
  | _ => none

private def draftTagCases : List (String × List DraftWriteGuard.Mutation × List String) := [
    ("git_tag_moves_before_publish", [.publish], ["moved"]),
    ("git_tag_lookup_fails_before_upload", [.upload, .publish], ["unavailable", "current"]),
    ("malformed_git_ref_before_delete", [.delete, .upload, .publish], ["invalid", "current", "current"]),
    ("git_tag_moves_after_delete", [.delete, .upload, .publish], ["current", "moved", "current"]),
    ("git_tag_moves_after_patch", [.publish], ["current", "moved"]),
    ("annotated_tag_still_authorizes_publish", [.publish], ["annotated", "annotated"])
  ]

private def draftWriteCases : List
    (String × List DraftWriteGuard.Mutation × List DraftWriteGuard.Observation × List String) :=
  draftStatusCases.map (fun (id, mutations, observations) =>
    (id, mutations, observations, List.replicate (mutations.length + 1) "current")) ++
  draftTagCases.map (fun (id, mutations, tags) =>
    (id, mutations, List.replicate mutations.length .expected, tags))

private def draftWriteCorpus : String := String.join <| draftWriteCases.map fun (id, mutations, observations, tags) =>
  let evidence := observations.zipWith (fun draft tag => (⟨draft, observedTagCommit tag⟩ : DraftWriteGuard.Evidence)) tags
  let sent := DraftWriteGuard.approved 1 mutations evidence
  let allSent := sent.length == mutations.length
  let confirmed := TagCommit.allows allSent 1 (tags[sent.length]?.bind observedTagCommit)
  let attempts := observations.take (sent.length + 1)
  let tagReads := (attempts.takeWhile (· == .expected)).length + if allSent then 1 else 0
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "draft-write-guard"), ("id", .str id),
    ("plan", Lean.toJson (mutations.map mutationName)), ("observations", Lean.toJson (observations.map observationName)),
    ("git_tags", Lean.toJson tags), ("tag_reads", Lean.toJson tagReads),
    ("expected", Lean.toJson (sent.map mutationName)),
    ("succeeded", Lean.toJson confirmed)
  ]).compress ++ "\n"

private def publicationTagCorpus : String := String.join <|
  [("tag_moved_blocks_draft_creation", "missing", "moved"),
   ("missing_git_ref_blocks_draft_creation", "missing", "unavailable"),
   ("moved_git_tag_blocks_published_retry_confirmation", "published", "moved")].map
  fun (id, phase, tag) =>
    let confirmed := TagCommit.allows true 1 (observedTagCommit tag)
    (Lean.Json.mkObj [
      ("schema", Lean.toJson (1 : Nat)), ("mode", .str "publication-tag"), ("id", .str id),
      ("phase", .str phase), ("git_tag", .str tag),
      ("create", Lean.toJson (phase == "missing" && confirmed)), ("succeeded", Lean.toJson confirmed)
    ]).compress ++ "\n"

private def replacementCases : List (String × String × List UploadIdentity.Row) :=
  let planned := { name := "SHA256SUMS", assetId := some 100, verified := false : UploadIdentity.Row }
  let other := { name := "payload.zip", assetId := some 101, verified := true : UploadIdentity.Row }
  [
    ("unchanged_draft_replacement", "unchanged", [planned, other]),
    ("renamed_asset_is_retained", "renamed", [{ planned with name := "retained-backup" }, other]),
    ("verified_asset_is_retained", "verified", [{ planned with verified := true }, other]),
    ("verified_replacement_is_retained", "verified_new_id",
      [{ planned with assetId := some 1100, verified := true }, other]),
    ("missing_target_can_be_uploaded", "missing", [other]),
    ("new_mismatching_id_is_not_deleted", "different_id", [{ planned with assetId := some 1100 }, other]),
    ("duplicate_asset_id_halts_repair", "duplicate_id",
      [planned, { planned with name := "duplicate" }, other]),
    ("duplicate_asset_name_halts_repair", "duplicate_name",
      [planned, { planned with assetId := some 1100 }, other])
  ]

private def replacementWrites : UploadIdentity.ReplacementDecision → List String
  | .keep => ["PATCH"]
  | .upload => ["POST", "PATCH"]
  | .replace => ["DELETE", "POST", "PATCH"]
  | .stop => []

private def replacementCorpus : String := String.join <| replacementCases.map fun (id, change, rows) =>
  let writes := replacementWrites (UploadIdentity.refreshedReplacement "SHA256SUMS" 100 rows)
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "replacement-guard"), ("id", .str id),
    ("plan", Lean.toJson (replacementWrites .replace)), ("replacement", .str change),
    ("observations", Lean.toJson (List.replicate 3 "expected")), ("expected", Lean.toJson writes),
    ("succeeded", Lean.toJson (!writes.isEmpty))
  ]).compress ++ "\n"

private structure DeletionRecoveryCase where
  id : String
  reply : Reply
  recovery : DraftWriteGuard.Observation
  replacement : String
  assets : Option (List UploadIdentity.Row)

private def deletionRecoveryCases : List DeletionRecoveryCase :=
  let planned := { name := "SHA256SUMS", assetId := some 100, verified := false : UploadIdentity.Row }
  let other := { name := "payload.zip", assetId := some 101, verified := true : UploadIdentity.Row }
  [
    ⟨"lost_delete_reply_with_absent_asset", .appliedWithoutReply, .expected, "unchanged", some [other]⟩,
    ⟨"rejected_delete_with_asset_still_present", .rejected, .expected, "unchanged", some [planned, other]⟩,
    ⟨"rejected_delete_with_asset_now_absent", .rejected, .expected, "missing", some [other]⟩,
    ⟨"lost_delete_reply_with_verified_replacement", .appliedWithoutReply, .expected, "verified_new_id",
      some [{ planned with assetId := some 1100, verified := true }, other]⟩,
    ⟨"lost_delete_reply_with_different_asset_id", .appliedWithoutReply, .expected, "different_id",
      some [{ planned with assetId := some 1100 }, other]⟩,
    ⟨"lost_delete_reply_with_duplicate_asset_ids", .appliedWithoutReply, .expected, "duplicate_id",
      some [planned, { planned with name := "duplicate" }, other]⟩,
    ⟨"lost_delete_reply_with_unavailable_draft_read", .appliedWithoutReply, .unavailable, "unchanged", none⟩,
    ⟨"lost_delete_reply_with_already_published_release", .appliedWithoutReply, .alreadyPublished, "unchanged", none⟩
  ]

private def deletionRecoveryCorpus : String := String.join <| deletionRecoveryCases.map fun fixture =>
  let decision := UploadIdentity.afterDeletion "SHA256SUMS" 100 fixture.reply fixture.assets
  let writes := "DELETE" :: replacementWrites decision
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "deletion-recovery"), ("id", .str fixture.id),
    ("plan", Lean.toJson (replacementWrites .replace)), ("delete_reply", .str (replyName fixture.reply)),
    ("recovery", .str fixture.replacement),
    ("observations", Lean.toJson ["expected", observationName fixture.recovery, "expected", "expected"]),
    ("expected", Lean.toJson writes), ("succeeded", Lean.toJson (writes.contains "PATCH"))
  ]).compress ++ "\n"

private def sourceAssets : List PyPISource.Asset := [
  ⟨"SHA256SUMS", 101, some 1, true⟩,
  ⟨"hoimin-1.2.3-py3-none-macosx_11_0_arm64.whl", 102, some 2, true⟩,
  ⟨"hoimin-1.2.3-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl", 103, some 3, true⟩,
  ⟨"hoimin-1.2.3-py3-none-win_amd64.whl", 104, some 4, true⟩
]

private def sourceFiles (scenario : String) : List PyPISource.Asset :=
  if scenario == "replacement" then sourceAssets.map fun row =>
    { row with id := row.id + 100, digest := row.digest.map (· + 10) }
  else sourceAssets

private def sourceSnapshot (scenario : String) : Option PyPISource.Snapshot :=
  let current := { id := 42, tag := "v1.2.3", assets := sourceFiles scenario : PyPISource.Snapshot }
  match scenario with
  | "unavailable" => none
  | "prerelease" => some { current with prerelease := true }
  | "draft" => some { current with draft := true }
  | "wrong_release" => some { current with id := 99 }
  | "retagged" => some { current with tag := "v1.2.4" }
  | "different_asset" => some { current with assets := sourceAssets.modify 0 (fun row => { row with id := 1101 }) }
  | "missing_asset" => some { current with assets := sourceAssets.dropLast }
  | "duplicate_id" => some { current with assets := sourceAssets.modify 3 (fun row => { row with id := 101 }) }
  | "different_digest" => some { current with assets := sourceAssets.modify 0 (fun row => { row with digest := some 99 }) }
  | "no_digests" => some { current with assets := sourceAssets.map (fun row => { row with digest := none }) }
  | _ => some current

private structure SourceCase where
  id : String
  initial : String := "current"
  final : String := "current"
  transfer : String := "current"
  remoteTag : String := "current"
  pinManifest : Bool := false
  replaceLocalManifest : Bool := false
  preparedWheelChange : String := "none"

private def sourceCases : List SourceCase := [
  { id := "same_snapshot_authorizes_pypi_source" },
  { id := "legacy_null_digests_keep_the_same_pinned_assets", initial := "no_digests", final := "no_digests" },
  { id := "newly_reported_digests_match_the_downloads", initial := "no_digests" },
  { id := "prerelease_during_download_blocks_staging", final := "prerelease" },
  { id := "draft_during_download_blocks_staging", final := "draft" },
  { id := "tag_changed_during_download_blocks_staging", final := "retagged" },
  { id := "other_release_id_blocks_staging", final := "wrong_release" },
  { id := "asset_replaced_during_download_blocks_staging", final := "different_asset" },
  { id := "asset_digest_changed_during_download_blocks_staging", final := "different_digest" },
  { id := "asset_disappeared_during_download_blocks_staging", final := "missing_asset" },
  { id := "final_read_failure_blocks_staging", final := "unavailable" },
  { id := "corrupt_download_blocks_staging", transfer := "corrupt" },
  { id := "prerelease_lookup_blocks_downloads", initial := "prerelease" },
  { id := "duplicate_asset_id_blocks_downloads", initial := "duplicate_id" },
  { id := "same_annotated_git_tag_authorizes_staging", remoteTag := "annotated" },
  { id := "moved_git_tag_blocks_pypi_staging", remoteTag := "moved" },
  { id := "unavailable_git_tag_blocks_pypi_staging", remoteTag := "unavailable" },
  { id := "invalid_git_tag_reply_blocks_pypi_staging", remoteTag := "invalid" },
  { id := "publisher_manifest_pin_matches_original_release", pinManifest := true },
  { id := "publisher_manifest_pin_applies_without_github_digests",
    initial := "no_digests", final := "no_digests", pinManifest := true },
  { id := "replacement_assets_for_same_commit_fail_manifest_pin",
    initial := "replacement", final := "replacement", pinManifest := true },
  { id := "manifest_changed_after_download_fails_pin", pinManifest := true, replaceLocalManifest := true },
  { id := "prepared_wheel_changed_before_attestation_fails", pinManifest := true,
    preparedWheelChange := "after_preparation" },
  { id := "wheel_changed_during_attestation_lookup_fails", pinManifest := true,
    preparedWheelChange := "while_fetching_attestation" },
  { id := "manual_recovery_can_select_new_manifest_for_same_commit",
    initial := "replacement", final := "replacement" }
]

private def preparedWheelEvidence (files : List PyPISource.Download) (change : String) :
    List PyPISource.WheelEvidence :=
  ((files.filter (fun file => file.name.endsWith ".whl")).zipIdx).map fun (file, index) =>
    let changed := index == 0 && change != "none"
    let observed := if changed then file.digest + 100 else file.digest
    ⟨file.digest, if changed && change == "after_preparation" then observed else file.digest,
      observed, observed⟩

private def pypiSourceCorpus : String := String.join <| sourceCases.map fun fixture =>
  let start := (sourceSnapshot fixture.initial).getD { id := 0, tag := "", assets := [] }
  let needed := sourceAssets.map PyPISource.Asset.name
  let eligible := PyPISource.published "v1.2.3" start && PyPISource.scopedAssets needed start.assets &&
    needed.all (fun name => (PyPISource.namedAsset name start.assets).isSome)
  let received : List PyPISource.Download := (sourceFiles fixture.initial).map fun asset =>
    ⟨asset.name, asset.id, if fixture.transfer == "corrupt" && asset.id == 101 then 99 else
      asset.digest.getD 0⟩
  let finalRead := eligible && received.all (fun file =>
    (PyPISource.namedAsset file.name start.assets).any (fun asset =>
      PyPISource.agreesWithDigest asset.digest file.digest))
  let downloadedIds := if !eligible then [] else
    (if finalRead then received else received.take 1).map PyPISource.Download.id
  let sourceVerified := finalRead &&
    PyPISource.authorized "v1.2.3" needed start (sourceSnapshot fixture.final) received
  let expectedManifest := if fixture.pinManifest then some 1 else none
  let usedManifest := if fixture.replaceLocalManifest then 11 else
    (received.find? (·.name == "SHA256SUMS")).map PyPISource.Download.digest |>.getD 0
  (Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "pypi-source"), ("id", .str fixture.id),
    ("initial", .str fixture.initial), ("final", .str fixture.final), ("transfer", .str fixture.transfer),
    ("remote_tag", .str fixture.remoteTag), ("read_tag", Lean.toJson sourceVerified),
    ("pin_manifest", Lean.toJson fixture.pinManifest),
    ("replace_local_manifest", Lean.toJson fixture.replaceLocalManifest),
    ("prepared_wheel_change", .str fixture.preparedWheelChange),
    ("downloads", Lean.toJson downloadedIds), ("read_final", Lean.toJson finalRead),
    ("succeeded", Lean.toJson (PyPISource.stagingAllowed sourceVerified 1
      (observedTagCommit fixture.remoteTag) expectedManifest usedManifest &&
      (preparedWheelEvidence received fixture.preparedWheelChange).all PyPISource.WheelEvidence.matches))
  ]).compress ++ "\n"

private def corpus : String :=
  publicationCorpus ++ uploadIdentityCorpus ++ draftWriteCorpus ++ publicationTagCorpus ++
    replacementCorpus ++ deletionRecoveryCorpus ++ pypiSourceCorpus

private def assetSnapshot (release : Release assetCount) : List Asset :=
  match release with
  | .missing => []
  | .draft assets | .published assets => (List.finRange assetCount).map assets.required

private def publishesChangedAsset (step : Release assetCount → Job assetCount → Result assetCount)
    (before : Release assetCount) : List (Job assetCount) → Bool
  | [] => false
  | job :: rest => match before, (step before job).release with
    | .published _, _ => false
    | _, .published assets => (List.finRange assetCount).any fun name => assets.required name != .verified
    | _, after => publishesChangedAsset step after rest

private def variants : List (String × (Release assetCount → Job assetCount → Result assetCount)) := [
  ("assume_uploaded_bytes_equal_verified_bytes", fun release job =>
    run release { job with changedAfterVerification := fun _ => false }),
  ("trust_uploaded_bytes", fun release job =>
    let upload name := if (job.upload name) = Upload.storedWithoutReply then
      Upload.acknowledged else job.upload name
    run release { job with upload := upload }),
  ("assume_release_id", fun release job => run release { job with lookupId := true }),
  ("treat_publish_as_acknowledged", fun release job => run release { job with publish :=
    if job.publish = .appliedWithoutReply then .acknowledged else job.publish })
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale GitHub release publication corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let ignoresDuplicateIds := fun release (job : Job assetCount) => reconciled release {
      job with
      finalDraftAssets := if job.finalDraftAssets == .duplicateId then .current else job.finalDraftAssets
      publishedAssets := if job.publishedAssets == .duplicateId then .current else job.publishedAssets
      publishedListing := if job.publishedListing == .duplicateId then .current else job.publishedListing
    }
    for case in fixtures.filter (fun fixture => fixture.jobs.any fun job =>
        job.finalDraftAssets == .duplicateId || job.publishedAssets == .duplicateId ||
          job.publishedListing == .duplicateId) do
      if replay ignoresDuplicateIds case.initial case.jobs == replay reconciled case.initial case.jobs then
        IO.eprintln s!"missed reused asset ID in {case.id}"
        return 2
      IO.println s!"ignores_reused_asset_id: {case.id}"
    if UploadIdentity.transportTarget 42 (some 99) [99] ==
        UploadIdentity.transportTarget 42 (some 99) [99] true then
      IO.eprintln "missed GitHub release publication variant: upload_by_tag"
      return 2
    IO.println "upload_by_tag: tag_reassigned"
    let some (staleId, _, _) := draftStatusCases.find? (fun (_, plan, observations) =>
        observations.head? == some .expected &&
          (DraftWriteGuard.approved 1 plan (observations.map (⟨·, some 1⟩))).length < plan.length) | do
      IO.eprintln "missed GitHub release publication variant: reuses_previous_draft_check"
      return 2
    IO.println s!"reuses_previous_draft_check: {staleId}"
    let some (missingTagId, _, _) := draftTagCases.find? (fun (_, plan, tags) =>
        let expected := tags.map (fun tag => (⟨.expected, observedTagCommit tag⟩ : DraftWriteGuard.Evidence))
        (DraftWriteGuard.approved 1 plan expected).length < plan.length) | do
      IO.eprintln "missed GitHub release publication variant: trusts_draft_tag_name_as_commit"
      return 2
    IO.println s!"trusts_draft_tag_name_as_commit: {missingTagId}"
    let some (renamedId, _, _) := replacementCases.find? (fun (_, change, rows) =>
        change == "renamed" &&
          replacementWrites (UploadIdentity.refreshedReplacement "SHA256SUMS" 100 rows) !=
            replacementWrites .replace) | do
      IO.eprintln "missed GitHub release publication variant: reuses_stale_replacement_plan"
      return 2
    IO.println s!"reuses_stale_replacement_plan: {renamedId}"
    let some recovered := deletionRecoveryCases.find? (fun fixture =>
        fixture.reply == .appliedWithoutReply &&
          UploadIdentity.afterDeletion "SHA256SUMS" 100 fixture.reply fixture.assets == .upload) | do
      IO.eprintln "missed GitHub release publication variant: assumes_failed_delete_had_no_effect"
      return 2
    IO.println s!"assumes_failed_delete_had_no_effect: {recovered.id}"
    let needed := sourceAssets.map PyPISource.Asset.name
    let start := sourceSnapshot "current"
    let some stable := start | return 2
    let downloaded : List PyPISource.Download := sourceAssets.map fun row =>
      ⟨row.name, row.id, row.digest.getD 0⟩
    if !(PyPISource.authorized "v1.2.3" needed stable start downloaded) ||
        PyPISource.authorized "v1.2.3" needed stable (sourceSnapshot "prerelease") downloaded then
      IO.eprintln "missed PyPI source variant: trusts_initial_release_status"
      return 2
    IO.println "trusts_initial_release_status: prerelease_during_download_blocks_staging"
    let some moved := sourceCases.find? (fun fixture =>
        let verified := PyPISource.authorized "v1.2.3" needed stable (sourceSnapshot fixture.final) downloaded
        PyPISource.stagingAllowed verified 1 (observedTagCommit "current") none 1 &&
          !(PyPISource.stagingAllowed verified 1 (observedTagCommit fixture.remoteTag) none 1)) | do
      IO.eprintln "missed PyPI source variant: trusts_checkout_tag_without_rechecking"
      return 2
    IO.println s!"trusts_checkout_tag_without_rechecking: {moved.id}"
    let replacement := sourceSnapshot "replacement"
    let some replacementRelease := replacement | return 2
    let replacementFiles := (sourceFiles "replacement").map fun row =>
      (⟨row.name, row.id, row.digest.getD 0⟩ : PyPISource.Download)
    let verified := PyPISource.authorized "v1.2.3" needed replacementRelease replacement replacementFiles
    if !(PyPISource.stagingAllowed verified 1 (some 1) none 11) ||
        PyPISource.stagingAllowed verified 1 (some 1) (some 1) 11 then
      IO.eprintln "missed PyPI source variant: omits_published_manifest_pin"
      return 2
    IO.println "omits_published_manifest_pin: replacement_assets_for_same_commit_fail_manifest_pin"
    let some changedWheel := sourceCases.find? (fun fixture =>
        let evidence := preparedWheelEvidence downloaded fixture.preparedWheelChange
        let rehashed := evidence.map fun wheel =>
          { wheel with manifestDigest := wheel.preparedDigest }
        rehashed.all PyPISource.WheelEvidence.matches &&
          !(evidence.all PyPISource.WheelEvidence.matches)) | do
      IO.eprintln "missed PyPI source variant: adopts_rehashed_prepared_wheel"
      return 2
    IO.println s!"adopts_rehashed_prepared_wheel: {changedWheel.id}"
    let some staleInventory := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
        job.publishedStatus == .wrongTag && (reconciled fixture.initial job true false).succeeded &&
          !(reconciled fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: trust_published_inventory_identity"
      return 2
    IO.println s!"trust_published_inventory_identity: {staleInventory.id}"
    let some conflictingChannel := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
        job.publishedStatus == .prerelease &&
          (reconciled fixture.initial { job with publishedStatus := .current }).succeeded &&
          !(reconciled fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: accept_prerelease_publication"
      return 2
    IO.println s!"accept_prerelease_publication: {conflictingChannel.id}"
    let some changedSnapshot := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
        job.finalDraftAssets == .mismatching &&
          (reconciled fixture.initial { job with finalDraftAssets := .current }).calls.contains .publish &&
          !(reconciled fixture.initial job).calls.contains .publish) | do
      IO.eprintln "missed GitHub release publication variant: ignores_final_draft_assets"
      return 2
    IO.println s!"ignores_final_draft_assets: {changedSnapshot.id}"
    let some publishedSnapshot := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
        job.publishedAssets != .current &&
          (reconciled fixture.initial { job with publishedAssets := .current }).succeeded &&
          !(reconciled fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: ignores_published_response_assets"
      return 2
    IO.println s!"ignores_published_response_assets: {publishedSnapshot.id}"
    let some ackWitness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
        job.publish == .acknowledged && job.publishedListing == .mismatching &&
          (reconciled fixture.initial job false).succeeded &&
          !(reconciled fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: trust_acknowledgement"
      return 2
    IO.println s!"trust_acknowledgement: {ackWitness.id}"
    for (name, variant) in variants do
      if let some witness := fixtures.find? (fun fixture =>
          replay variant fixture.initial fixture.jobs != replay unchecked fixture.initial fixture.jobs) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed GitHub release publication variant: {name}"
        return 2
    let some witness := fixtures.find? (fun fixture =>
        publishesChangedAsset unchecked fixture.initial fixture.jobs &&
          !publishesChangedAsset checked fixture.initial fixture.jobs) | do
      IO.eprintln "missed GitHub release publication variant: bypass_draft_asset_check"
      return 2
    IO.println s!"bypass_draft_asset_check: {witness.id}"
    let some witness := fixtures.find? (fun fixture =>
        replay (uploadDirectory checked) fixture.initial fixture.jobs != replay checked fixture.initial fixture.jobs) | do
      IO.eprintln "missed GitHub release publication variant: upload_entire_local_directory"
      return 2
    IO.println s!"upload_entire_local_directory: {witness.id}"
    let original := fun release job => run release job true
    let some witness := fixtures.find? (fun fixture => match fixture.initial, fixture.jobs with
      | .published _, job :: _ =>
        job.lookupId && job.publishedListing == .current &&
          (original fixture.initial job).succeeded && !(checked fixture.initial job).succeeded
      | _, _ => false) | do
      IO.eprintln "missed GitHub release publication variant: omit_published_release_verification"
      return 2
    IO.println s!"omit_published_release_verification: {witness.id}"
    let some witness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
      job.publish == .appliedWithoutReply && !(original fixture.initial job).succeeded &&
        (checked fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: treat_lost_reply_as_failure"
      return 2
    IO.println s!"treat_lost_reply_as_failure: {witness.id}"
    let some witness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
      let repaired := reconciled fixture.initial job
      let original := checked fixture.initial job
      (assetSnapshot fixture.initial).head? == some .verified &&
        (assetSnapshot repaired.release).head? == some .verified &&
        (assetSnapshot original.release).head? == some .missing) | do
      IO.eprintln "missed GitHub release publication variant: replace_verified_assets"
      return 2
    IO.println s!"replace_verified_assets: {witness.id}"
    let some witness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
      !(checked fixture.initial job).succeeded && (reconciled fixture.initial job).succeeded &&
        (List.finRange assetCount).any (fun name => job.upload name == .storedWithoutReply)) | do
      IO.eprintln "missed GitHub release publication variant: trust_upload_exit_status"
      return 2
    IO.println s!"trust_upload_exit_status: {witness.id}"
    let some witness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
      job.initialListing != .current && (checked fixture.initial job).calls.contains .createDraft &&
        !(reconciled fixture.initial job).calls.contains .createDraft) | do
      IO.eprintln "missed GitHub release publication variant: create_after_failed_listing"
      return 2
    IO.println s!"create_after_failed_listing: {witness.id}"
    let some witness := fixtures.find? (fun fixture => fixture.jobs.head?.any fun job =>
      job.create == .appliedWithoutReply && !(checked fixture.initial job).succeeded &&
        (reconciled fixture.initial job).succeeded) | do
      IO.eprintln "missed GitHub release publication variant: fail_on_lost_create_reply"
      return 2
    IO.println s!"fail_on_lost_create_reply: {witness.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_github_release_publication --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.GitHubReleasePublicationAuditMain

def main := ReleaseOracle.Cli.GitHubReleasePublicationAuditMain.main
