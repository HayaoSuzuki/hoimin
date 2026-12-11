module PyPIReleaseSourceTest {
  import PyPIReleaseSource.* from "./pypi_release_source"

  action chosen = init.then(selectRelease)
  action downloaded = fetch(false, true).then(fetch(false, true))

  run samePublishedReleaseCanStageTest = chosen.then(downloaded).then(confirm(false))
    .then(confirmTag(false)).then(stage)
    .expect(s.phase == Staged and Safety)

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

  run replacementWithSameCommitBlocksStagingTest = init.then(replacementReady).then(stage)
    .expect(s.phase == Failed and s.usedManifest == ReplacementManifest and Safety)

  run ignoringPublisherManifestViolatesSafetyTest = init.then(replacementReady)
    .then(stageWithPolicy(true)).expect(s.phase == Staged and not(Safety))

  run manualRecoveryCanUseCurrentManifestTest = initManual.then(replacementReady).then(stage)
    .expect(s.phase == Staged and s.usedManifest == ReplacementManifest and Safety)

  run rechecksManifestUsedForWheelValidationTest = chosen.then(downloaded).then(confirm(false))
    .then(confirmTag(false)).then(replaceLocalManifest(ReplacementManifest)).then(stage)
    .expect(s.phase == Failed and s.usedManifest == ReplacementManifest and Safety)
}
