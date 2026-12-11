module SmokeArtifactSnapshotTest {
  import SmokeArtifactSnapshot.* from "./smoke_artifact_snapshot"

  action archiveReady = init.then(choose(Archive, Approved(Original)))
  action openInputs = openArtifact(false).then(copyArtifact(false)).then(openManifest(false))
  action archiveRun = archiveReady.then(openInputs).then(authorizeManifest(true, false))
    .then(observe(true)).then(observe(true))
  action abiWheelReady = init.then(choose(AbiWheel, Approved(Original)))
  action uvxFinished = abiWheelReady.then(openInputs).then(authorizeManifest(true, false)).then(observe(true))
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

  run refusesChangedReleaseArtifactBeforeUseTest = archiveReady.then(changeSource(Replacement))
    .then(openInputs).then(authorizeManifest(true, false))
    .expect(s.phase == Refused and s.observed == [] and Safety)

  run bypassingManifestReceiptViolatesSafetyTest = archiveReady.then(changeSource(Replacement))
    .then(openInputs).then(authorizeManifest(false, false))
    .expect(s.phase == Exercising and not(Safety))

  run missingManifestRowBlocksAbiAndInstallTest = init.then(choose(AbiWheel, MissingAsset))
    .then(openInputs).then(authorizeManifest(true, false))
    .expect(s.phase == Refused and s.observed == [] and Safety)

  run developerSmokeAcceptsCapturedLocalArtifactTest = init.then(choose(Wheel, Standalone))
    .then(changeSource(Replacement)).then(openArtifact(false)).then(copyArtifact(false)).then(observe(true))
    .expect(s.observed == [(Metadata, Replacement)] and Safety)

  run refusalOfArtifactFifoTest =
    init.then(rejectsArtifactFifoStep).then(rejectsArtifactFifoStep)
      .then(rejectsArtifactFifoStep).expect(s.phase == Refused and Safety)

  run blockingArtifactOpenViolatesSafetyTest =
    init.then(waitsForArtifactFifoStep).then(waitsForArtifactFifoStep)
      .then(waitsForArtifactFifoStep).expect(s.phase == WaitingForWriter and not(Safety))

  run refusalOfManifestFifoTest =
    archiveReady.then(openArtifact(false)).then(copyArtifact(false))
      .then(changeManifest(Fifo, true)).then(openManifest(false)).expect(s.phase == Refused and Safety)

  run blockingManifestOpenViolatesSafetyTest =
    archiveReady.then(openArtifact(false)).then(copyArtifact(false))
      .then(changeManifest(Fifo, true)).then(openManifest(true)).expect(s.phase == WaitingForWriter and not(Safety))

  run standaloneNeverOpensTheManifestTest =
    init.then(choose(Wheel, Standalone)).then(changeManifest(Fifo, true))
      .then(openArtifact(false)).then(copyArtifact(false)).expect(s.phase == Exercising and Safety)

  run changedManifestPathKeepsOpenedManifestTest =
    archiveReady.then(openInputs).then(changeManifest(Fifo, true))
      .then(authorizeManifest(true, false)).expect(s.phase == Exercising and Safety)

  run rereadingRepairedManifestViolatesSafetyTest =
    archiveReady.then(openArtifact(false)).then(copyArtifact(false)).then(changeManifest(Regular, false))
      .then(openManifest(false)).then(changeManifest(Regular, true))
      .then(authorizeManifest(true, true)).expect(s.phase == Exercising and not(Safety))

  run rereadingArtifactAfterOpenViolatesSafetyTest =
    init.then(choose(Wheel, Standalone)).then(openArtifact(false)).then(changeSource(Replacement))
      .then(copyArtifact(true)).expect(s.phase == Exercising and not(Safety))

  run refusesOptimizedStartupBeforeOpeningInputTest =
    init.then(refusesOptimizedStartupStep).expect(s.phase == Refused and s.openedArtifact == Unseen and Safety)

  run ignoringOptimizedStartupViolatesSafetyTest =
    init.then(ignoresValidationStartupStep).expect(s.phase == Ready and not(Safety))
}
