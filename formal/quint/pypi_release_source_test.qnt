module PyPIReleaseSourceTest {
  import PyPIReleaseSource.* from "./pypi_release_source"

  action chosen = init.then(selectRelease)
  action downloaded = fetch(false, true).then(fetch(false, true))

  run samePublishedReleaseCanStageTest = chosen.then(downloaded).then(confirm(false)).then(stage)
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
    .expect(s.phase == Ready and not(Safety))

  run statusCanStillChangeAfterConfirmationTest = chosen.then(downloaded)
    .then(confirm(false)).then(changeRemote(prerelease)).then(stage)
    .expect(s.remote == prerelease and s.phase == Staged and Safety)
}
