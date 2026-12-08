module SbomCaptureTest {
  import SbomCapture.* from "./sbom_capture"

  action changedLockCheck(body: Body): bool =
    preclean(Separate, false).then(runCommands(body, Changed, members))
      .then(inspectLock(true)).then(restoreLock(true))

  action writeFromCleanCapture(destination: Destination, transfer: Transfer): bool =
    preclean(destination, false).then(runCommands(Complete, Original, members))
      .then(inspectLock(true)).then(cleanSidecars(false)).then(checkResult(false)).then(writeOutput(transfer))

  run reportsLockChangeAfterRestorationTest = init.then(changedLockCheck(Complete))
    .then(cleanSidecars(false)).then(checkResult(false))
    .expect(s.result == LockChanged and s.lock == Original and Safety)

  run reportsCargoErrorAfterRestoringDeletedLockTest = init.then(preclean(Separate, false))
    .then(runCommands(CargoError, Missing, members)).then(inspectLock(true)).then(restoreLock(true))
    .then(cleanSidecars(false)).then(checkResult(false))
    .expect(s.result == BodyFailed and s.lock == Original and s.sidecars == Set() and Safety)

  run cleanupErrorLeavesLaterSidecarsTest = init.then(changedLockCheck(CargoError)).then(cleanSidecars(true))
    .expect(s.result == CleanupFailed and s.lock == Original and s.sidecars == Set(1, 2, 3) and Safety)

  run captureCanOverwriteLockTest = init.then(writeFromCleanCapture(LockPath, Written))
    .expect(s.result == Succeeded and s.lock == LockCapture and Safety)

  run captureCanRecreateSidecarTest = init.then(writeFromCleanCapture(FirstSidecar, Written))
    .expect(s.result == Succeeded and s.sidecars == Set(0) and Safety)

  run outputErrorLeavesAPrefixTest = init.then(writeFromCleanCapture(Separate, WrotePrefix))
    .expect(s.result == WriteFailed and s.output == Prefix and s.lock == Original and Safety)
}
