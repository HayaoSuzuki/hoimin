module SbomCaptureTest {
  import SbomCapture.* from "./sbom_capture"

  action changedLockCheck(body: Body): bool =
    preclean(Separate, false, false).then(runCommands(body, Changed, members))
      .then(inspectLock(true)).then(restoreLock(true))

  action writeFromCleanCapture(destination: Destination, transfer: Transfer): bool =
    preclean(destination, false, false).then(runCommands(Complete, Original, members))
      .then(inspectLock(true)).then(cleanSidecars(false)).then(checkResult(false)).then(stageOutput(transfer, false))

  run reportsLockChangeAfterRestorationTest = init.then(changedLockCheck(Complete))
    .then(cleanSidecars(false)).then(checkResult(false))
    .expect(s.result == LockChanged and s.lock == Original and Safety)

  run reportsCargoErrorAfterRestoringDeletedLockTest = init.then(preclean(Separate, false, false))
    .then(runCommands(CargoError, Missing, members)).then(inspectLock(true)).then(restoreLock(true))
    .then(cleanSidecars(false)).then(checkResult(false))
    .expect(s.result == BodyFailed and s.lock == Original and s.sidecars == Set() and Safety)

  run cleanupErrorLeavesLaterSidecarsTest = init.then(changedLockCheck(CargoError)).then(cleanSidecars(true))
    .expect(s.result == CleanupFailed and s.lock == Original and s.sidecars == Set(1, 2, 3) and Safety)

  run rejectsLockAliasBeforePrecleanTest = init.then(preclean(LockPath, false, false))
    .expect(s.result == AliasRejected and s.lock == Original and s.sidecars == members and Safety)

  run rejectsSidecarAliasBeforePrecleanTest = init.then(preclean(FirstSidecar, false, false))
    .expect(s.result == AliasRejected and s.sidecars == members and Safety)

  run outputErrorKeepsPreviousContentsTest = init.then(writeFromCleanCapture(Separate, WrotePrefix))
    .expect(s.result == WriteFailed and s.output == Previous and s.lock == Original and Safety)

  run completeDraftIsStillPrivateTest = init.then(writeFromCleanCapture(Separate, Written))
    .expect(s.phase == ReadyToReplace and s.output == Previous and Safety)
    .then(stopBeforeReplace)
    .expect(s.result == Interrupted and s.output == Previous and Safety)

  run reportsReplacementErrorWithoutPublishingTest = init.then(writeFromCleanCapture(Separate, Written))
    .then(installOutput(RenameError))
    .expect(s.result == WriteFailed and s.output == Previous and Safety)

  run lostReplyRetainsCompleteCaptureTest = init.then(writeFromCleanCapture(Separate, Written))
    .then(installOutput(ReplacedBeforeError))
    .expect(s.result == WriteFailed and s.output == Capture and Safety)
}
