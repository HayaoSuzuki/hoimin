module ReportPublicationTest {
  import ReportPublicationModel(ALLOW_UNCHECKED = false).* from "./report_publication"

  action stageReport(report: RunReport): bool = start(report, false)
    .then(finishRun(false)).then(closeFrame(true, true)).then(syncFile(true))

  action validateGood = checkArchive(goodReadback)
  action install = publish(temporaryId, true, false)

  run incompleteRunCanBeSavedAndKeepsItsStatusTest = init
    .then(stageReport(incompleteRun)).then(validateGood).then(install)
    .expect(savedIncomplete and exitStatus(s.report, s.result) == 4 and Safety)

  run baselineFailureCanBeSavedAndKeepsItsStatusTest = init
    .then(stageReport(baselineFailed)).then(validateGood).then(install)
    .expect(s.result == Saved and exitStatus(s.report, s.result) == 3)

  run sealedAndSyncedArchiveStillNeedsReadbackTest = init
    .then(stageReport(completeRun)).then(install.fail())

  run overLimitArchiveFailsRequestedSaveTest = init
    .then(stageReport(completeRun)).then(checkArchive({ ...goodReadback, readerAccepted: false }))
    .expect(rejectedReadback and s.destination == Vacant and exitStatus(s.report, s.result) == 2)

  run reportWithoutFinalEventCannotBeSavedTest = init
    .then(stageReport(missingFinalEvent)).then(validateGood)
    .expect(rejectedReadback and s.destination == Vacant)

  run wrongFileEvidenceCannotPublishTest = init
    .then(stageReport(completeRun)).then(checkArchive({ ...goodReadback, file: temporaryId + 1 }))
    .expect(rejectedReadback and s.destination == Vacant)

  run differentDecodedBytesCannotPublishTest = init
    .then(stageReport(completeRun)).then(checkArchive({ ...goodReadback, decoded: 2 }))
    .expect(rejectedReadback and s.destination == Vacant)

  run substitutedPublicationSourceCannotPublishTest = init
    .then(stageReport(completeRun)).then(validateGood)
    .then(publish(temporaryId + 1, true, false))
    .expect(s.result == Failed(PublishFailed) and s.destination == Vacant)

  run originalDestinationIsPreservedTest = init
    .then(start(completeRun, true))
    .expect(s.result == Failed(DestinationOccupied) and s.destination == Existing(41) and not(s.temporary))

  run lateDestinationIsPreservedThroughCleanupTest = init
    .then(stageReport(completeRun)).then(validateGood).then(competingFile)
    .then(install).then(discardTemporary)
    .expect(protectedCollision and not(s.temporary) and Safety)

  run diskFailureOnlyLeavesOwnedTemporaryTest = init
    .then(start(completeRun, false)).then(failWrite)
    .expect(s.result == Failed(WriteFailed) and s.destination == Vacant and s.temporary)
    .then(discardTemporary).expect(s.destination == Vacant and not(s.temporary))

  run syncFailurePreventsPublicationTest = init
    .then(start(completeRun, false)).then(finishRun(false)).then(closeFrame(true, true)).then(syncFile(false))
    .expect(s.result == Failed(SyncFailed) and s.destination == Vacant)

  run frameCloseCannotCompleteBeforeWriteSettlementTest = init
    .then(start(completeRun, false)).then(finishRun(false)).then(closeFrame(true, false).fail())

  run interruptionBeforePublicationDoesNotExposeArchiveTest = init
    .then(stageReport(completeRun)).then(validateGood).then(stop(Interrupted))
    .expect(s.destination == Vacant and exitStatus(s.report, s.result) == 130)

  run interruptionAfterCommitCannotWithdrawArchiveTest = init
    .then(stageReport(completeRun)).then(validateGood).then(install)
    .expect(s.result == Saved).then(stop(Interrupted).fail())

  run deadlineBeforePublicationLeavesExistingEntryTest = init
    .then(stageReport(completeRun)).then(competingFile).then(stop(Deadline)).then(discardTemporary)
    .expect(s.destination == Existing(42) and exitStatus(s.report, s.result) == 4 and Safety)

  run cancellationStatusTakesPrecedenceOverSaveFailureTest = init
    .then(start(cancelledRun, false)).then(failWrite)
    .expect(exitStatus(s.report, s.result) == 130)

  run saveCapacityFailureAllowsLaterTestAndPreservesRunSummaryTest = init
    .then(start(completeRun, false)).then(failCapacity)
    .expect(s.liveRun == Running and s.diagnostic == SaveError(CapacityFailed))
    .then(executeNextMutant).then(finishRun(false)).then(finishCommand)
    .expect(runSucceededAfterSaveFailure and s.destination == Vacant and Safety)

  run commandCannotReturnWhenOnlyArchiveHasFailedTest = init
    .then(start(completeRun, false)).then(failWrite).then(finishCommand.fail())

  run rewritingLiveSummaryToSaveFailureViolatesSafetyTest = init
    .then(start(completeRun, false)).then(failWrite).then(finishRun(true))
    .expect(s.liveRun == SummarySent(2) and not(Safety))
}
