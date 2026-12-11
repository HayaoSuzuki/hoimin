module GitHubDraftWriteGuardTest {
  import GitHubDraftWriteGuard.* from "./github_draft_write_guard"

  action deleted = begin([Delete, Upload, Publish]).then(observe).then(write(false))

  run aNewObservationIsRequiredAfterDeleteTest = init.then(deleted)
    .then(changeRemote(AlreadyPublished)).then(observe)
    .expect(s.phase == Halted and s.written == [Delete] and Safety)

  run reuseCanAuthorizeWriteAgainstPublishedReleaseTest = init.then(deleted)
    .then(changeRemote(AlreadyPublished)).then(write(true))
    .expect(s.written == [Delete, Upload] and not(Safety))

  run oneObservationPerWriteAllowsCompleteRepairTest = init.then(deleted)
    .then(observe).then(write(false)).then(observe).then(write(false))
    .expect(s.phase == Finished and s.written == [Delete, Upload, Publish] and Safety)

  run stateChangeBetweenAssetsStopsNextDeleteTest =
    init.then(begin([Upload, Delete, Upload, Publish])).then(observe).then(write(false))
      .then(changeRemote(OtherTag)).then(observe)
      .expect(s.phase == Halted and s.written == [Upload] and Safety)

  run prereleaseBetweenDeleteAndUploadStopsRepairTest = init.then(deleted)
    .then(changeRemote(Prerelease)).then(observe)
    .expect(s.phase == Halted and s.written == [Delete] and Safety)

  run ignoringPrereleaseBreaksDraftWriteSafetyTest = init.then(deleted)
    .then(changeRemote(Prerelease)).then(observeWithPolicy(true)).then(write(false))
    .expect(s.written == [Delete, Upload] and not(Safety))

  run observationDoesNotMakeApiWriteAtomicTest = init.then(begin([Publish])).then(observe)
    .then(changeRemote(OtherTag)).then(write(false))
    .expect(s.phase == Finished and s.written == [Publish] and Safety)
}
