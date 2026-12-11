module SmokeArtifactSnapshotTest {
  import SmokeArtifactSnapshot.* from "./smoke_artifact_snapshot"

  action archiveReady = init.then(choose(Archive, Approved(Original)))
  action archiveRun = archiveReady.then(capture(true)).then(observe(true)).then(observe(true))
  action abiWheelReady = init.then(choose(AbiWheel, Approved(Original)))
  action uvxFinished = abiWheelReady.then(capture(true)).then(observe(true))
    .then(observe(true)).then(observe(true))

  run archiveReportDescribesExtractedBytesTest = archiveRun.then(changeSource(Replacement)).then(observe(true))
    .expect(s.phase == Done and s.observed == [(Extract, Original), (Execute, Original), (Report, Original)] and Safety)

  run lateArchiveRereadViolatesSafetyTest = archiveRun.then(changeSource(Replacement)).then(observe(false))
    .expect(s.phase == Done and not(Safety))

  run abiAndBothInstallersShareTheWheelTest = uvxFinished.then(changeSource(Replacement)).then(observe(true))
    .then(observe(true)).then(changeSource(Unseen)).then(observe(true))
    .expect(s.phase == Done and s.observed[3] == (Pip, Original) and Safety)

  run mutablePipPathViolatesSafetyTest = uvxFinished.then(changeSource(Replacement)).then(observe(false))
    .expect(s.observed[3] == (Pip, Replacement) and not(Safety))

  run refusesChangedReleaseArtifactBeforeUseTest = archiveReady.then(changeSource(Replacement)).then(capture(true))
    .expect(s.phase == Refused and s.observed == [] and Safety)

  run bypassingManifestReceiptViolatesSafetyTest = archiveReady.then(changeSource(Replacement)).then(capture(false))
    .expect(s.phase == Exercising and not(Safety))

  run missingManifestRowBlocksAbiAndInstallTest = init.then(choose(AbiWheel, MissingAsset)).then(capture(true))
    .expect(s.phase == Refused and s.observed == [] and Safety)

  run developerSmokeAcceptsCapturedLocalArtifactTest = init.then(choose(Wheel, Standalone))
    .then(changeSource(Replacement)).then(capture(true)).then(observe(true))
    .expect(s.observed == [(Metadata, Replacement)] and Safety)
}
