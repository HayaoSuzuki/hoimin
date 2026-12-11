module ReleaseVersionTransactionTest {
  import ReleaseVersionTransaction.* from "./release_version_transaction"

  action stage = transfer(true)
  action stageTwo = stage.then(stage)
  action prepare = validate(true).then(open).then(mark).then(startStaging).then(stageTwo).then(stageTwo)
  action reclaimThree = validate(true).then(open).then(discardDraft).then(discardDraft)
    .then(discardDraft).then(startStaging).then(stageTwo).then(stageTwo)
  action close = finishInstall.then(removeMarker).then(finish)
  action replaceTwo = replace.then(replace)
  action install = replaceTwo.then(replaceTwo).then(close)

  run invalidMetadataPreservesFilesTest = init.then(begin(Dev)).then(validate(false))
    .expect(s.result == InvalidMetadata and s.disk == original and Safety)

  run incompleteFinalStagePreservesFilesTest = init.then(begin(Dev)).then(validate(true))
    .then(open).then(mark).then(startStaging).then(stageTwo).then(stage).then(transfer(false))
    .then(discardDraft).then(discardDraft).then(discardDraft).then(discardDraft).then(removeMarker).then(finish)
    .expect(s.result == TransferFailed and s.disk == original and Safety)

  run retryAfterExitKeepsCompleteFilesTest = init.then(begin(Dev)).then(prepare).then(replace)
    .then(stop).expect(s.result == Interrupted and s.directory == Marked and s.drafts == 3 and s.disk.get(CargoManifest) == CargoDev
      and s.disk.get(PythonManifest) == Original and Safety)
    .then(begin(Dev)).then(reclaimThree).then(install)
    .expect(s.result == Updated and s.directory == Missing and s.disk == files.mapBy(file => draft(Dev, file)) and Safety)

  run competitorCanRetryAfterOwnerFinishesTest = init.then(begin(Dev)).then(prepare).then(replace)
    .then(compete(false)).expect(s.busy and s.disk.get(CargoManifest) == CargoDev and Safety)
    .then(replace).then(replaceTwo).then(close)
    .expect(s.result == Updated and s.disk == files.mapBy(file => draft(Dev, file)) and Safety)
    .then(begin(Stable)).then(prepare).then(install)
    .expect(s.result == Updated and s.disk == files.mapBy(_ => StableVersion) and Safety)

  run stopBeforeMarkLeavesAnEmptyDirectoryThatCanBeClaimedTest = init
    .then(begin(Dev)).then(validate(true)).then(open).then(stop)
    .expect(s.directory == Empty and s.disk == original and Safety)
    .then(begin(Stable)).then(prepare).then(install)
    .expect(s.result == Updated and s.directory == Missing and Safety)

  run secondExitDuringReclaimPreservesTheInstalledPrefixTest = init
    .then(begin(Dev)).then(prepare).then(replace).then(stop)
    .then(begin(Stable)).then(validate(true)).then(open).then(discardDraft).then(stop)
    .expect(s.result == Interrupted and s.directory == Marked and s.drafts == 2 and
      s.disk.get(CargoManifest) == CargoDev and s.disk.get(PythonManifest) == Original and Safety)

  run foreignDirectoryIsPreservedTest = init.then(foreignStage)
    .then(begin(Dev)).then(validate(true)).then(open)
    .expect(s.result == StageConflict and s.directory == Foreign and s.disk == original and Safety)

  run skippingDirectoryRemovalViolatesSafetyTest = init
    .then(begin(Dev)).then(prepare).then(replaceTwo).then(replaceTwo)
    .then(finishInstall).then(removeMarker).then(leavesStageStep)
    .expect(s.phase == Idle and s.directory == Empty and not(Safety))
}
