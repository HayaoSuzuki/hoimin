module GitHubReleasePublicationTest {
  import GitHubReleasePublication.* from "./github_release_publication"

  action createForUpload = inspect.then(create(Acknowledged))
  action uploadAll = transfer(2, Uploaded).then(transfer(1, Uploaded))
    .then(transfer(3, Uploaded)).then(finishUpload)
  action lookupAndCheck = lookupId(true).then(checkDraftAssets(true, false))

  run createCanSucceedWithoutItsReplyTest = init.then(inspect).then(create(AppliedWithoutReply))
    .expect(s.release == Draft and s.phase == Failed and Safety)
    .then(inspect).then(uploadAll).then(lookupAndCheck).then(publish(Acknowledged))
    .expect(s.release == Published and s.phase == Succeeded and Safety)

  run clobberCanRemoveAnAssetAndStillFailTest = initDraft.then(inspect)
    .then(transfer(1, RemovedThenFailed)).then(transfer(2, Unchanged)).then(transfer(3, Uploaded))
    .then(finishUpload)
    .expect(s.release == Draft and s.phase == Failed and s.assets.get(1) == Absent
      and s.assets.get(2) == Starter and s.assets.get(3) == Verified and Safety)
    .then(inspect).then(uploadAll).then(lookupAndCheck).then(publish(Acknowledged))
    .expect(complete and s.extraAsset and s.release == Published and Safety)

  run storedAssetWithLostResponseBlocksPublishTest = init.then(createForUpload)
    .then(transfer(1, StoredWithoutReply)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload)
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)
    .then(lookupId(true).fail())

  run idLookupFailureLeavesDraftTest = init.then(createForUpload).then(uploadAll)
    .then(lookupId(false)).expect(complete and s.release == Draft and s.phase == Failed and Safety)
    .then(publish(Acknowledged).fail())

  run lostPublishResponseReusesPublishedReleaseTest = init.then(createForUpload).then(uploadAll)
    .then(lookupAndCheck).then(publish(AppliedWithoutReply))
    .expect(s.release == Published and s.phase == ConfirmingPublication and Safety)
    .then(confirmPublication(true)).then(checkPublishedAssets(true))
    .expect(s.release == Published and s.phase == Succeeded and Safety)
    .then(transfer(1, RemovedThenFailed).fail())

  run lostResponseWithUnavailableConfirmationCanRetryTest = init.then(createForUpload).then(uploadAll)
    .then(lookupAndCheck).then(publish(AppliedWithoutReply)).then(confirmPublication(false))
    .expect(s.release == Published and s.phase == Failed and Safety)
    .then(inspect).then(lookupId(true)).then(checkPublishedAssets(true))
    .expect(s.phase == Succeeded and s.acknowledged == Set() and Safety)

  run lostResponseWithBadListingFailsTest = init.then(createForUpload).then(uploadAll)
    .then(lookupAndCheck).then(publish(AppliedWithoutReply)).then(confirmPublication(true))
    .then(checkPublishedAssets(false)).expect(s.release == Published and s.phase == Failed and Safety)

  run rejectedPublicationRemainsDraftTest = init.then(createForUpload).then(uploadAll)
    .then(lookupAndCheck).then(publish(Rejected)).then(confirmPublication(true))
    .expect(s.release == Draft and s.phase == Failed and Safety)

  run preexistingPublicationWithDifferentAssetFailsTest = init.then(loadPublished(Previous))
    .then(inspect).then(lookupId(true)).then(checkPublishedAssets(true))
    .expect(s.release == Published and s.assets.get(1) == Previous and s.phase == Failed and Safety)

  run trustingPublishedStateViolatesSafetyTest = init
    .then(trustsPublishedStateStep).then(trustsPublishedStateStep)
    .expect(s.phase == Succeeded and not(Safety))

  run unavailableAssetListingLeavesDraftTest = init.then(createForUpload).then(uploadAll)
    .then(lookupId(true)).then(checkDraftAssets(false, false))
    .expect(complete and s.release == Draft and s.phase == Failed and Safety)
    .then(publish(Acknowledged).fail())

  run changedUploadRemainsDraftUntilCorrectedTest = init.then(createForUpload)
    .then(transfer(1, UploadedChanged)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload).then(lookupAndCheck)
    .expect(s.release == Draft and s.assets.get(1) == Changed and s.phase == Failed and Safety)
    .then(inspect).then(uploadAll).then(lookupAndCheck).then(publish(Acknowledged))
    .expect(complete and s.release == Published and Safety)

  run storedAssetsWithoutAcknowledgementCannotReachListingTest = init.then(createForUpload)
    .then(transfer(1, StoredWithoutReply)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(trustsStoredAssetsStep).expect(not(Safety))

  run bypassingDraftDigestComparisonViolatesSafetyTest = init.then(createForUpload)
    .then(transfer(1, UploadedChanged)).then(transfer(2, Uploaded)).then(transfer(3, Uploaded))
    .then(finishUpload).then(lookupId(true)).then(bypassesAssetCheckStep).expect(not(Safety))

  run newUnverifiedLocalAssetIsNeverUploadedTest = init.then(createForUpload)
    .then(addUnverifiedLocalAsset).then(uploadAll).then(lookupAndCheck).then(publish(Acknowledged))
    .expect(s.localExtra and not(s.extraAsset) and s.release == Published and Safety)
}
