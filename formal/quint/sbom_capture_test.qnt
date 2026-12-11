module SbomCaptureTest {
  import SbomCapture.* from "./sbom_capture"

  action writeFromCleanCapture(transfer: Transfer): bool =
    preclean(Separate, false, false).then(runCommands(Complete, Original))
      .then(checkResult(true, false)).then(stageOutput(transfer, false))

  run reportsPrivateLockChangeTest = init.then(preclean(Separate, false, false))
    .then(runCommands(Complete, Changed)).then(checkResult(true, false))
    .expect(s.result == LockChanged and s.sidecars == Set() and Safety)

  run commandErrorSurvivesPrivateLockDeletionTest = init.then(preclean(Separate, false, false))
    .then(runCommands(CargoError, Missing)).then(checkResult(false, false))
    .expect(s.result == BodyFailed and s.sidecars == Set() and Safety)

  run precleanFailureLeavesLaterSidecarsTest = init.then(preclean(Separate, true, false))
    .expect(s.result == PrecleanFailed and s.sidecars == Set(1, 2, 3) and Safety)

  run rejectsLockAliasBeforePrecleanTest = init.then(preclean(LockPath, false, false))
    .expect(s.result == AliasRejected and s.sidecars == members and Safety)

  run rejectsSidecarAliasBeforePrecleanTest = init.then(preclean(FirstSidecar, false, false))
    .expect(s.result == AliasRejected and s.sidecars == members and Safety)

  run outputErrorKeepsPreviousContentsTest = init.then(writeFromCleanCapture(WrotePrefix))
    .expect(s.result == WriteFailed and s.output == Previous and Safety)

  run completeDraftIsStillPrivateTest = init.then(writeFromCleanCapture(Written))
    .expect(s.phase == ReadyToReplace and s.output == Previous and Safety)
    .then(stopBeforeReplace)
    .expect(s.result == Interrupted and s.output == Previous and Safety)

  run reportsReplacementErrorWithoutPublishingTest = init.then(writeFromCleanCapture(Written))
    .then(installOutput(RenameError))
    .expect(s.result == WriteFailed and s.output == Previous and Safety)

  run lostReplyRetainsCompleteCaptureTest = init.then(writeFromCleanCapture(Written))
    .then(installOutput(ReplacedBeforeError))
    .expect(s.result == WriteFailed and s.output == Capture and Safety)
}
