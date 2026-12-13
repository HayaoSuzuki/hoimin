module GitHubDraftWriteGuardTest {
  import GitHubDraftWriteGuard.* from "./github_draft_write_guard"

  action verifyDraftAndTag = observe.then(observeTag(false))
  action deleted = begin([Delete, Upload, Publish]).then(verifyDraftAndTag).then(write(false))

  run aNewObservationIsRequiredAfterDeleteTest = init.then(deleted)
    .then(changeRemote(AlreadyPublished)).then(observe)
    .expect(s.phase == Halted and s.written == [Delete] and Safety)

  run reuseCanAuthorizeWriteAgainstPublishedReleaseTest = init.then(deleted)
    .then(changeRemote(AlreadyPublished)).then(write(true))
    .expect(s.written == [Delete, Upload] and not(Safety))

  run oneObservationPerWriteAllowsCompleteRepairTest = init.then(deleted)
    .then(verifyDraftAndTag).then(write(false)).then(verifyDraftAndTag).then(write(false))
    .then(confirmPublication(true))
    .expect(s.phase == Finished and s.written == [Delete, Upload, Publish] and Safety)

  run stateChangeBetweenAssetsStopsNextDeleteTest =
    init.then(begin([Upload, Delete, Upload, Publish])).then(verifyDraftAndTag).then(write(false))
      .then(changeRemote(OtherTag)).then(observe)
      .expect(s.phase == Halted and s.written == [Upload] and Safety)

  run prereleaseBetweenDeleteAndUploadStopsRepairTest = init.then(deleted)
    .then(changeRemote(Prerelease)).then(observe)
    .expect(s.phase == Halted and s.written == [Delete] and Safety)

  run ignoringPrereleaseBreaksDraftWriteSafetyTest = init.then(deleted)
    .then(changeRemote(Prerelease)).then(observeWithPolicy(true)).then(observeTag(false)).then(write(false))
    .expect(s.written == [Delete, Upload] and not(Safety))

  run movedTagBlocksPublishTest = init.then(begin([Publish])).then(observe)
    .then(changeTag(OtherCommit)).then(observeTag(false))
    .expect(s.phase == Halted and s.written == [] and Safety)

  run trustingReleaseLabelBreaksWriteSafetyTest = init.then(begin([Publish])).then(observe)
    .then(changeTag(OtherCommit)).then(observeTag(true)).then(write(false))
    .expect(s.written == [Publish] and not(Safety))

  run missingTagBlocksDraftCreationTest = init.then(beginMissing([Publish]))
    .then(changeTag(MissingTag)).then(observeTag(false))
    .expect(s.phase == Halted and s.written == [] and Safety)

  run movedTagBlocksConfirmationOnPublishedRetryTest = init.then(beginPublished)
    .then(changeTag(OtherCommit)).then(confirmPublication(true))
    .expect(s.phase == Halted and s.written == [] and Safety)

  run observationDoesNotMakeApiWriteAtomicTest = init.then(begin([Publish])).then(verifyDraftAndTag)
    .then(changeRemote(OtherTag)).then(changeTag(OtherCommit)).then(write(false))
    .expect(s.phase == AwaitingConfirmation and s.written == [Publish] and Safety)
    .then(confirmPublication(true)).expect(s.phase == Halted and Safety)
}
