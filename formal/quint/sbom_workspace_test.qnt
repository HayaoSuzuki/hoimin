module SbomWorkspaceTest {
  import SbomWorkspace.* from "./sbom_workspace"

  run survivorCannotChangeStampedCheckoutTest =
    init.then(begin).then(exitDriver).then(stamp).then(finishCargo(false)).then(publishRetry)
      .expect(s.checkout == Stamped and s.oldWorkspace == Corrupted and Safety)

  run lateSidecarCannotChangeNewCaptureTest =
    init.then(begin).then(exitDriver).then(stamp).then(publishRetry).then(finishCargo(false))
      .expect(s.report == Captured(Stamped) and not(s.checkoutSidecar) and Safety)

  run sharedCheckoutAdmitsOrphanWriteTest =
    init.then(begin).then(exitDriver).then(stamp).then(finishCargo(true)).expect(not(Safety))
}
