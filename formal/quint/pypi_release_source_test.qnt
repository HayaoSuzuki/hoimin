module PyPIReleaseSourceTest {
  import PyPIReleaseSource.* from "./pypi_release_source"

  action chosen = init.then(selectRelease)
  action downloaded = fetch(false, true).then(fetch(false, true))
  action ready = chosen.then(downloaded).then(confirm(false)).then(confirmTag(false))
  action attestAndCopy = beginAttestation(false).then(verifyAttestation(s.preparedWheel))
    .then(finishCopy(s.preparedWheel))
  action stage = prepareWheel(false).then(attestAndCopy)

  run samePublishedReleaseCanStageTest = chosen.then(downloaded).then(confirm(false))
    .then(confirmTag(false)).then(stage)
    .expect(s.phase == Staged and Safety)

  action reorderedDownload = all { s' = { ...initialState(ReorderedManifest), remote: reordered } }
    .then(selectRelease).then(downloaded)

  run reorderedLinuxTagsCanStageTest = reorderedDownload.then(confirm(false)).then(confirmTag(false))
    .then(stage).expect(s.phase == Staged and s.verifiedSubject == ReorderedWheel and Safety)

  run changedOrderWithSameAssetIdFailsTest = chosen.then(downloaded)
    .then(changeRemote({ ...original, wheel: ReorderedWheel })).then(confirm(false))
    .expect(s.phase == Failed and Safety)

  run otherTagOrderInManifestFailsTest = initManual
    .then(changeRemote({ ...original, wheel: ReorderedWheel })).then(selectRelease).then(downloaded)
    .then(confirm(false)).then(confirmTag(false)).then(prepareWheel(false))
    .expect(s.phase == Failed and Safety)

  run otherTagOrderInSubjectFailsTest = reorderedDownload.then(confirm(false)).then(confirmTag(false))
    .then(prepareWheel(false)).then(beginAttestation(false)).then(verifyAttestation(PublishedWheel))
    .expect(s.phase == Failed and Safety)

  run prereleaseDuringDownloadBlocksStagingTest = chosen.then(changeRemote(prerelease))
    .then(downloaded).then(confirm(false))
    .expect(s.phase == Failed and Safety)

  run replacedAssetBlocksStagingTest = chosen.then(downloaded).then(changeRemote(assetChanged))
    .then(confirm(false)).expect(s.phase == Failed and Safety)

  run reacquiringAssetsByTagViolatesSafetyTest = chosen.then(changeRemote(switched))
    .then(fetch(true, true)).expect(not(Safety))

  run trustingInitialStatusViolatesSafetyTest = chosen.then(downloaded)
    .then(changeRemote(prerelease)).then(confirm(true))
    .expect(s.phase == CheckingTag and not(Safety))

  run movedTagBlocksStagingTest = chosen.then(changeTagCommit(DifferentCommit))
    .then(downloaded).then(confirm(false)).then(confirmTag(false))
    .expect(s.phase == Failed and Safety)

  run deletedTagBlocksStagingTest = chosen.then(downloaded).then(confirm(false))
    .then(changeTagCommit(NoCommit)).then(confirmTag(false))
    .expect(s.phase == Failed and Safety)

  run trustingCheckoutTagViolatesSafetyTest = chosen.then(changeTagCommit(DifferentCommit))
    .then(downloaded).then(confirm(false)).then(confirmTag(true))
    .expect(s.phase == Ready and not(Safety))

  run statusCanStillChangeAfterConfirmationTest = chosen.then(downloaded)
    .then(confirm(false)).then(changeRemote(prerelease)).then(confirmTag(false))
    .then(changeTagCommit(NoCommit)).then(stage)
    .expect(s.remote == prerelease and s.remoteCommit == NoCommit and s.phase == Staged and Safety)

  action replacementReady = changeRemote(replaced).then(selectRelease).then(downloaded)
    .then(confirm(false)).then(confirmTag(false))

  run replacementWithSameCommitBlocksStagingTest = init.then(replacementReady).then(prepareWheel(false))
    .expect(s.phase == Failed and s.usedManifest == ReplacementManifest and Safety)

  run ignoringPublisherManifestViolatesSafetyTest = init.then(replacementReady)
    .then(prepareWheel(true)).then(attestAndCopy).expect(s.phase == Staged and not(Safety))

  run manualRecoveryCanUseCurrentManifestTest = initManual.then(replacementReady).then(stage)
    .expect(s.phase == Staged and s.usedManifest == ReplacementManifest and Safety)

  run rechecksManifestUsedForWheelValidationTest = chosen.then(downloaded).then(confirm(false))
    .then(confirmTag(false)).then(replaceLocalManifest(ReplacementManifest)).then(prepareWheel(false))
    .expect(s.phase == Failed and s.usedManifest == ReplacementManifest and Safety)

  run replacedPreparedWheelBlocksAttestationTest = ready.then(prepareWheel(false))
    .then(replacePreparedWheel(ReplacementWheel)).then(beginAttestation(false))
    .expect(s.phase == Failed and s.requestedSubject == PublishedWheel and Safety)

  run adoptingRehashedWheelViolatesSafetyTest = ready.then(prepareWheel(false))
    .then(replacePreparedWheel(ReplacementWheel)).then(beginAttestation(true))
    .then(verifyAttestation(ReplacementWheel)).then(finishCopy(ReplacementWheel))
    .expect(s.phase == Staged and not(Safety))

  run differentSubjectDuringLookupBlocksStagingTest = ready.then(prepareWheel(false))
    .then(beginAttestation(false)).then(replacePreparedWheel(ReplacementWheel))
    .then(verifyAttestation(ReplacementWheel))
    .expect(s.phase == Failed and Safety)

  run changedCopyAfterAttestationBlocksStagingTest = ready.then(prepareWheel(false))
    .then(beginAttestation(false)).then(verifyAttestation(PublishedWheel))
    .then(finishCopy(ReplacementWheel)).expect(s.phase == Failed and Safety)
}
