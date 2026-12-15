module ReportExportTest {
  import ReportExportModel(ALLOW_EARLY_RELEASE = false).* from "./report_export"
  import ReportPublicationModel(ALLOW_UNCHECKED = false) as Publication from "./report_publication"
  import ReportStagingBudgetModel(LIMITS = { decoded: 2, stored: 2, owned: 5, reserve: 2 })
    as Budget from "./report_staging_budget"

  action opened = start(Publication::completeRun)
  action finished = opened.then(finishRun)
  action waitingForReadBack = finished.then(reserve(Budget::enough)).then(settle(true))
    .then(closeFrame).then(beginSync).then(finishSync(true)).then(beginReadBack)
  action checkedArchive = waitingForReadBack.then(finishReadBack(true))

  run outputFlagDoesNotChangeDefaultRoutesTest = init.expect(all {
    admit(Run, NoPath) == DefaultOutput, admit(Verify, NoPath) == DefaultOutput,
    admit(Preview, NoPath) == DefaultOutput, admit(Other, NoPath) == DefaultOutput,
    admit(Verify, Unoccupied) == NamedArchive, admit(Run, Unoccupied) == NamedArchive,
  })

  run previewCannotStartAnArchiveTest = init
    .then(startArchive(Preview, Unoccupied, Publication::completeRun).fail())

  run archiveConflictCannotStartExecutionTest = init.expect(all {
    admit(Run, Occupied) == Rejected, admit(Verify, ConflictingArtifact) == Rejected,
    admit(Other, Unoccupied) == Rejected,
  })

  run footerMustSettleBeforeSealingTest = init.then(finished)
    .then(reserve(Budget::enough)).then(closeFrame.fail())

  run refusedFooterCannotBeReadBackOrPublishedTest = init.then(finished)
    .then(reserve(Budget::lowDestination)).then(observeWriteFailure)
    .expect(rejectsFooter and Safety).then(beginInstall.fail())

  run liveOutputFailureDiscardsArchiveOnlyAfterPendingWriteSettlesTest = init
    .then(opened).then(feed).then(reserve(Budget::enough))
    .then(failLiveOutput).then(cancelStaging).expect(cancelledPendingWrite and Safety)
    .then(settle(true)).then(confirmDiscard).expect(Safety).then(beginInstall.fail())

  run stopBeforeAdmissionPreventsPublicationTest = init.then(checkedArchive)
    .then(stop(Publication::Interrupted)).then(cancelStaging).then(confirmDiscard)
    .then(finishCommand).expect(Safety).then(beginInstall.fail())

  run unconfirmedInstallCanSettleAndTransferOwnershipTest = init.then(checkedArchive)
    .then(beginInstall).then(stopWaiting(false)).then(finishInstall(true, false))
    .expect(lateCommit and Safety).then(finishCommand.fail())

  run pendingInstallPreventsDiscardTest = init.then(checkedArchive)
    .then(beginInstall).then(stopWaiting(false)).then(confirmDiscard.fail())

  run pendingReadBackPreventsDiscardTest = init.then(waitingForReadBack)
    .then(stop(Publication::Interrupted)).then(cancelStaging).then(confirmDiscard.fail())

  run stoppedReadBackCannotAuthorizeLateInstallationTest = init.then(waitingForReadBack)
    .then(stop(Publication::Interrupted)).then(finishReadBack(true)).expect(ignoredReadBack and Safety)
    .then(beginInstall.fail())

  run unconfirmedInstallPreservesInterruptionStatusTest = init.then(checkedArchive)
    .then(beginInstall).then(stopWaiting(true)).then(finishInstall(false, false))
    .expect(handoff.wait == InstallationUnconfirmed(130) and Safety)

  run lateDestinationCollisionKeepsByteChargeUntilDiscardTest = init.then(checkedArchive)
    .then(beginInstall).then(competingFile).then(stopWaiting(false)).then(finishInstall(true, false))
    .expect(collisionRetainsCharge and Safety).then(cancelStaging).then(confirmDiscard)
    .expect(not(collisionRetainsCharge) and Safety)

  run receiptCanExpireAfterPublicationTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, true)).then(stopDuringCleanup(false))
    .expect(lateCommit and Safety).then(settleAlias(false))
    .expect(savedWithAlias and Safety).then(finishCommand.fail())

  run receiptCanExpireDuringCollisionCleanupTest = init.then(checkedArchive)
    .then(beginInstall).then(competingFile).then(finishInstall(true, true))
    .then(cancelStaging).then(stopDuringCleanup(true))
    .expect(handoff.wait == InstallationUnconfirmed(130) and collisionRetainsCharge and Safety)
    .then(confirmDiscard).expect(not(collisionRetainsCharge) and Safety)

  run settledAliasCannotTimeOutInUnlinkTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, true)).then(settleAlias(true))
    .then(stopDuringCleanup(false).fail())

  run waiterCannotChangeItsCutoffTest = init.then(checkedArchive)
    .then(beginInstall).then(stopWaiting(false)).then(finishInstall(true, true))
    .then(stopDuringCleanup(true).fail())

  run directoryCutoffAfterRenameTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, false)).then(stopDuringRemoval(false))
    .expect(lateCommit and Safety).then(finishCommand.fail())

  run directoryCutoffAfterCollisionTest = init.then(checkedArchive)
    .then(beginInstall).then(competingFile).then(finishInstall(true, true))
    .then(cancelStaging).then(confirmDiscard).then(stopDuringRemoval(true))
    .expect(handoff.wait == InstallationUnconfirmed(130) and not(collisionRetainsCharge) and Safety)

  run ownedAliasPreventsDirectoryCutoffTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, true)).then(stopDuringRemoval(false).fail())

  run retainedAliasPreventsDirectoryCutoffTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, true)).then(settleAlias(false))
    .then(stopDuringRemoval(false).fail())

  run confirmedExitPreventsDirectoryCutoffTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, false)).then(finishCommand)
    .then(stopDuringRemoval(false).fail())

  run publishedHardLinkSurvivesStagingAliasCleanupErrorTest = init.then(checkedArchive)
    .then(beginInstall).then(finishInstall(true, true)).then(settleAlias(false))
    .then(finishCommand).expect(savedWithAlias and Safety)
}
