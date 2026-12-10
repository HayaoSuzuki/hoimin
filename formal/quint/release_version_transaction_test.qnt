module ReleaseVersionTransactionTest {
  import ReleaseVersionTransaction.* from "./release_version_transaction"

  action stage = transfer(true)
  action stageTwo = stage.then(stage)
  action prepare = validate(true).then(stageTwo).then(stageTwo)
  action replaceTwo = replace.then(replace)
  action install = replaceTwo.then(replaceTwo).then(finish)

  run invalidMetadataPreservesFilesTest = init.then(begin(Dev)).then(validate(false))
    .expect(s.result == InvalidMetadata and s.disk == original and Safety)

  run incompleteFinalStagePreservesFilesTest = init.then(begin(Dev)).then(validate(true))
    .then(stageTwo).then(stage).then(transfer(false))
    .expect(s.result == TransferFailed and s.disk == original and Safety)

  run retryAfterExitKeepsCompleteFilesTest = init.then(begin(Dev)).then(prepare).then(replace)
    .then(stop).expect(s.result == Interrupted and s.disk.get(CargoManifest) == CargoDev
      and s.disk.get(PythonManifest) == Original and Safety)
    .then(begin(Dev)).then(prepare).then(install)
    .expect(s.result == Updated and s.disk == files.mapBy(file => draft(Dev, file)) and Safety)

  run competitorCanRetryAfterOwnerFinishesTest = init.then(begin(Dev)).then(prepare).then(replace)
    .then(compete(false)).expect(s.busy and s.disk.get(CargoManifest) == CargoDev and Safety)
    .then(replace).then(replaceTwo).then(finish)
    .expect(s.result == Updated and s.disk == files.mapBy(file => draft(Dev, file)) and Safety)
    .then(begin(Stable)).then(prepare).then(install)
    .expect(s.result == Updated and s.disk == files.mapBy(_ => StableVersion) and Safety)
}
