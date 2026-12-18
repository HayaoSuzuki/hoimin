module GitHubReleasePublicationTest {
  import GitHubReleasePublication.* from "./github_release_publication"

  // Only the observation may lag. A second create is never enabled.
  action stillAbsent = all {s.phase == ConfirmingCreation, s' = s}
  run delayedVisibilityTest = init.then(inspect).then(create(Acknowledged))
    .then(stillAbsent).then(stillAbsent).then(confirmCreation(true)).then(planDraft)
    .expect(s.phase == Uploading and s.attempts == 1)
  run visibilityBudgetExhaustedTest = init.then(inspect).then(create(Acknowledged))
    .then(stillAbsent).then(confirmCreation(false)).expect(s.phase == Failed)

  pure def eligible(public: bool, age: int, archive: bool): bool =
    public and age >= 604800 and archive
  run cleanupBoundaryTest = init.expect(eligible(true, 604800, true)
    and not(eligible(true, 604799, true)) and not(eligible(false, 700000, true))
    and not(eligible(true, 700000, false)))

  action planDraft = plan(true)
  action createForUpload = inspect.then(create(Acknowledged)).then(confirmCreation(true)).then(planDraft)
  action uploadAll = transfer(2, Uploaded).then(transfer(1, Uploaded))
    .then(transfer(3, Uploaded)).then(finishUpload)
  action repairAsset(name: int): bool = transfer(name, Uploaded).then(finishUpload)
  action checkSnapshot = checkDraftSnapshot(VerifiedSnapshot, false)
  action check = checkDraftAssets(true, false)
  action checkReady = check.then(checkSnapshot)

  action publishAndConfirm = publish(Acknowledged)
    .then(confirmPublication(true)).then(checkPublishedAssets(true))

  run createCanSucceedWithoutItsReplyTest = init.then(inspect).then(create(AppliedWithoutReply))
    .expect(s.release == Draft and s.phase == ConfirmingCreation and Safety)
    .then(confirmCreation(true)).then(planDraft).then(uploadAll).then(checkReady).then(publishAndConfirm)
    .expect(s.release == Published and s.phase == Succeeded and Safety)

  run unavailableInitialListingBlocksCreationTest = init.then(inspectUnavailable)
    .expect(s.release == Missing and s.phase == Failed and Safety)
    .then(create(Acknowledged).fail())

  run assumingAbsenceOnFailedListingViolatesSafetyTest = init
    .then(assumesMissingOnErrorStep).expect(not(Safety))

  run creationAcknowledgementRequiresConfirmationTest = init.then(inspect)
    .then(create(Acknowledged)).then(bypassesCreateConfirmationStep).expect(not(Safety))

  run rejectedCreateLeavesNoDraftAfterConfirmationTest = init.then(inspect)
    .then(create(Rejected)).then(confirmCreation(true))
    .expect(s.release == Missing and s.phase == Failed and Safety)

  run clobberCanRemoveAnUnverifiedAssetAndStillFailTest = initDraft.then(inspect).then(planDraft)
    .then(transfer(1, RemovedThenFailed)).then(transfer(2, Unchanged)).then(transfer(3, Uploaded))
    .then(finishUpload).then(check)
    .expect(s.release == Draft and s.phase == Failed and s.assets.get(1) == Absent
      and s.assets.get(2) == Starter and s.assets.get(3) == Verified and Safety)
    .then(inspect).then(planDraft).then(transfer(1, Uploaded)).then(repairAsset(2))
    .then(checkReady).then(publishAndConfirm)
    .expect(complete and s.extraAsset and s.release == Published and Safety)

  run storedAssetWithLostResponseCanPublishAfterVerificationTest = init.then(createForUpload)
    .then(transfer(1, StoredWithoutReply)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload).then(checkReady).then(publishAndConfirm)
    .expect(complete and s.release == Published and s.phase == Succeeded and Safety)

  run unavailableConfirmationLeavesDraftTest = init.then(inspect).then(create(Acknowledged))
    .then(confirmCreation(false)).expect(s.release == Draft and s.phase == Failed and Safety)
    .then(publish(Acknowledged).fail())

  run lostPublishResponseReusesPublishedReleaseTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(AppliedWithoutReply))
    .expect(s.release == Published and s.phase == ConfirmingPublication and Safety)
    .then(confirmPublication(true)).then(checkPublishedAssets(true))
    .expect(s.release == Published and s.phase == Succeeded and Safety)
    .then(transfer(1, RemovedThenFailed).fail())

  run lostResponseWithUnavailableConfirmationCanRetryTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(AppliedWithoutReply)).then(confirmPublication(false))
    .expect(s.release == Published and s.phase == Failed and Safety)
    .then(inspect).then(confirmPublication(true)).then(checkPublishedAssets(true))
    .expect(s.phase == Succeeded and s.selected == Set() and Safety)

  run lostResponseWithBadListingFailsTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(AppliedWithoutReply)).then(confirmPublication(true))
    .then(checkPublishedAssets(false)).expect(s.release == Published and s.phase == Failed and Safety)

  run acknowledgedPatchWithMismatchingPublishedAssetsFailsTest = init.then(createForUpload)
    .then(uploadAll).then(checkReady).then(publish(Acknowledged)).then(confirmPublication(true))
    .then(checkPublishedAssets(false))
    .expect(s.release == Published and s.phase == Failed and Safety)

  run acknowledgedPatchWithUnconfirmedIdentityFailsTest = init.then(createForUpload)
    .then(uploadAll).then(checkReady).then(publish(Acknowledged)).then(confirmPublication(false))
    .expect(s.release == Published and s.phase == Failed and Safety)

  run trustingAcknowledgedPatchViolatesSafetyTest = init.then(createForUpload)
    .then(uploadAll).then(checkReady).then(publishWithPolicy(Acknowledged, true))
    .expect(s.release == Published and s.phase == Succeeded and not(Safety))

  run rejectedPublicationRemainsDraftTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(Rejected)).then(confirmPublication(true))
    .expect(s.release == Draft and s.phase == Failed and Safety)

  run preexistingPublicationWithDifferentAssetFailsTest = init.then(loadPublished(Previous))
    .then(inspect).then(confirmPublication(true))
    .expect(s.release == Published and s.assets.get(1) == Previous and s.phase == Failed and Safety)

  run trustingPublishedStateViolatesSafetyTest = init
    .then(trustsPublishedStateStep).then(trustsPublishedStateStep)
    .expect(s.phase == Succeeded and not(Safety))

  run retaggedPublicationWithVerifiedAssetsFailsOnRetryTest = init.then(loadPublished(Verified))
    .then(inspect).then(confirmPublication(false))
    .expect(complete and s.phase == Failed and Safety)
    .then(checkPublishedAssets(true).fail())

  run matchingAssetsWithoutFreshIdentityViolateSafetyTest = init.then(loadPublished(Verified))
    .then(inspect).then(skipsExistingIdentityCheck).then(checkPublishedAssets(true))
    .expect(complete and s.phase == Succeeded and not(Safety))

  run stalePublishedResponseBlocksReuseTest = init.then(loadPublished(Verified)).then(inspect)
    .then(confirmPublicationWithSnapshot(true, FullRelease, ChangedSnapshot, false, false))
    .expect(complete and s.phase == Failed and Safety)
    .then(checkPublishedAssets(true).fail())

  run incompletePublishedResponseBlocksAcknowledgedWriteTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(Acknowledged))
    .then(confirmPublicationWithSnapshot(true, FullRelease, IncompleteSnapshot, false, false))
    .expect(complete and s.phase == Failed and Safety)
    .then(inspect).then(confirmPublication(true)).then(checkPublishedAssets(true))
    .expect(s.phase == Succeeded and Safety)

  run acceptingSeparateMatchingListingViolatesSafetyTest = init.then(loadPublished(Verified)).then(inspect)
    .then(confirmPublicationWithSnapshot(true, FullRelease, ChangedSnapshot, false, true))
    .then(checkPublishedAssets(true)).expect(s.phase == Succeeded and not(Safety))

  run acknowledgedPatchConfirmedAsPrereleaseFailsTest = init.then(createForUpload).then(uploadAll)
    .then(checkReady).then(publish(Acknowledged))
    .then(confirmPublicationWithPolicy(true, Prerelease, false))
    .expect(complete and s.release == Published and s.phase == Failed and Safety)

  run publishedRetryWithUnknownReleaseKindFailsTest = init.then(loadPublished(Verified)).then(inspect)
    .then(confirmPublicationWithPolicy(true, UnknownReleaseKind, false))
    .expect(complete and s.release == Published and s.phase == Failed and Safety)

  run acceptingPublishedPrereleaseViolatesSafetyTest = init.then(loadPublished(Verified)).then(inspect)
    .then(confirmPublicationWithPolicy(true, Prerelease, true)).then(checkPublishedAssets(true))
    .expect(complete and s.phase == Succeeded and not(Safety))

  run unavailableAssetListingLeavesDraftTest = init.then(createForUpload).then(uploadAll)
    .then(checkDraftAssets(false, false))
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)
    .then(publish(Acknowledged).fail())

  run changedUploadRemainsDraftUntilCorrectedTest = init.then(createForUpload)
    .then(transfer(1, UploadedChanged)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload).then(check)
    .expect(s.release == Draft and s.assets.get(1) == Changed and s.phase == Failed and Safety)
    .then(inspect).then(planDraft).then(repairAsset(1)).then(checkReady).then(publishAndConfirm)
    .expect(complete and s.release == Published and Safety)

  run completeDraftRetryOmitsUploadTest = init.then(createForUpload).then(uploadAll)
    .then(checkDraftAssets(false, false)).then(inspect).then(planDraft)
    .expect(s.phase == CheckingDraftSnapshot and s.selected == Set() and Safety)
    .then(checkSnapshot)
    .then(publishAndConfirm).expect(s.release == Published and Safety)

  run changedFinalDraftSnapshotBlocksPublishTest = init.then(createForUpload)
    .then(uploadAll).then(checkDraftAssets(true, false))
    .then(checkDraftSnapshot(ChangedSnapshot, false))
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)
    .then(publish(Acknowledged).fail())

  run ignoringChangedFinalDraftSnapshotViolatesSafetyTest = init.then(createForUpload)
    .then(uploadAll).then(checkDraftAssets(true, false))
    .then(checkDraftSnapshot(ChangedSnapshot, true))
    .expect(complete and s.phase == Publishing and not(Safety))

  run duplicateAssetIdAfterUploadBlocksPublicationTest = init.then(createForUpload)
    .then(uploadAll).then(checkDraftAssetsWithIds(true, repeatedIds, false))
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)

  run duplicateAssetIdInFinalDraftResponseBlocksPublicationTest = init.then(createForUpload)
    .then(uploadAll).then(checkDraftAssets(true, false))
    .then(checkDraftSnapshot(DuplicateIdsSnapshot, false))
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)

  run duplicateAssetIdInPublishedResponseBlocksReuseTest = init.then(loadPublished(Verified))
    .then(inspect)
    .then(confirmPublicationWithSnapshot(true, FullRelease, DuplicateIdsSnapshot, false, false))
    .expect(complete and s.release == Published and s.phase == Failed and Safety)

  run duplicateAssetIdInPublishedListingBlocksReceiptTest = init.then(loadPublished(Verified))
    .then(inspect).then(confirmPublication(true))
    .then(checkPublishedAssetsWithIds(true, repeatedIds, false))
    .expect(complete and s.release == Published and s.phase == Failed and Safety)
    .then(inspect).then(confirmPublication(true)).then(checkPublishedAssets(true))
    .expect(s.phase == Succeeded and Safety)

  run trustingDuplicateAssetIdsViolatesSafetyTest = init.then(ignoresDuplicateIdListingStep)
    .then(ignoresDuplicateIdListingStep).then(ignoresDuplicateIdListingStep)
    .then(ignoresDuplicateIdListingStep).expect(s.phase == Succeeded and not(Safety))

  run failedRepairPreservesVerifiedAssetsTest = init.then(loadPartiallyVerifiedDraft)
    .then(inspect).then(planDraft)
    .then(transfer(2, RemovedThenFailed)).then(repairAsset(3)).then(check)
    .expect(s.phase == Failed and s.assets.get(1) == Verified and Safety)

  run unavailablePreflightPreventsUploadTest = initDraft.then(inspect)
    .then(plan(false)).expect(s.phase == Failed and s.assets.get(1) == Previous and Safety)
    .then(transfer(1, RemovedThenFailed).fail())

  run clobberingVerifiedAssetsViolatesSafetyTest = init.then(loadPartiallyVerifiedDraft)
    .then(inspect).then(clobbersVerifiedAssetsStep).expect(not(Safety))

  run bypassingDraftDigestComparisonViolatesSafetyTest = init.then(createForUpload)
    .then(transfer(1, UploadedChanged)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload).then(bypassesAssetCheckStep).expect(not(Safety))

  run newUnverifiedLocalAssetIsNeverUploadedTest = init.then(createForUpload)
    .then(addUnverifiedLocalAsset).then(uploadAll).then(checkReady).then(publishAndConfirm)
    .expect(s.localExtra and not(s.extraAsset) and s.release == Published and Safety)
}
