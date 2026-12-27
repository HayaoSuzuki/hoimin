module ReleaseWheelStageTest {
  import ReleaseWheelStage.* from "./release_wheel_stage"

  action openStage = buildArchive(false)
  action writeTwo = copyNext.then(copyNext)

  // The old failure check re-ran stage. Compare every possible report
  // against that check, including wrong reports of otherwise valid errors.
  run failureClassificationTest = init.expect(cases.union(retries).forall(scenario =>
    wheelNames.forall(wheel => Set(Absent, Directory, Previous(15), Copied(16)).forall(before =>
      Set(SourceMissing, SourceIsDirectory, DestinationIsDirectory, TransferError, ContentChanged).forall(issue => {
        val failure = { wheel: wheel, issue: issue }
        val i = config(scenario)
        explainsFailure(i, failure, before) iff (stage(i, wheel, before).result == WheelFailed(failure))
      })))))

  run missingWheelDirectoryIsAnEmptySelectionTest = init.then(begin(Empty)).then(openStage)
    .expect(s.result == Staged and s.scanned and attempted == [] and Safety)

  run allWheelsUseTheEnumeratedOrderTest = init.then(begin(All)).then(openStage).then(writeTwo).then(copyNext)
    .expect(s.result == Staged and attempted == [Gamma, Alpha, Beta]
      and s.files.get(Spare) == Previous(15) and Safety)

  run incompleteArchiveSkipsWheelStagingTest = init.then(begin(FailedBody)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archiveResult == PartialArchive
      and s.archive == RetainedPrior and not(s.scanned) and Safety)

  run lateCloseErrorAlsoSkipsWheelStagingTest = init.then(begin(FailedClose)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archiveResult == LateArchiveError
      and s.archive == RetainedPrior and not(s.scanned) and Safety)

  run failedSourceOpenKeepsPriorWheelTest = init.then(begin(DisappearingSource)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: SourceMissing }) and attempted == [Alpha, Gamma]
      and s.files.get(Gamma) == Previous(15) and Safety)

  run emptyWheelOverwritesPriorBytesTest = init.then(begin(EmptySourceCase)).then(openStage).then(copyNext)
    .expect(s.result == Staged and s.files.get(Gamma) == Copied(0) and Safety)

  run matchedDirectoryFailsBeforeDestinationOpenTest = init.then(begin(SourceDirectoryCase)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Beta, issue: SourceIsDirectory })
      and s.files.get(Beta) == Absent and Safety)

  run destinationDirectoryStopsCopyTest = init.then(begin(DestinationDirectoryCase)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Beta, issue: DestinationIsDirectory })
      and s.files.get(Beta) == Directory and Safety)

  run copyErrorPreservesPriorWheelTest = init.then(begin(Interrupted)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: TransferError }) and attempted == [Alpha, Gamma]
      and s.files.get(Gamma) == Previous(15) and s.files.get(Beta) == Absent and Safety)

  run enumerationChangeMovesTheCompletedPrefixTest = init.then(begin(Reordered)).then(openStage).then(writeTwo)
    .expect(attempted == [Beta, Gamma] and s.files.get(Beta) == Copied(15)
      and s.files.get(Alpha) == Absent and Safety)

  run lateCopyErrorKeepsAbsentDestinationTest = init.then(begin(FullWritten)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Beta, issue: TransferError })
      and s.files.get(Beta) == Absent and Safety)

  run errorBeforeAnyDataKeepsAbsentDestinationTest = init.then(begin(ZeroWritten)).then(openStage).then(copyNext)
    .expect(s.result == WheelFailed({ wheel: Alpha, issue: TransferError })
      and s.files.get(Alpha) == Absent and Safety)

  run archiveRejectionPreservesPriorArchiveAndWheelsTest = init.then(begin(UnchangedArchive)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archive == RetainedPrior and not(s.scanned) and Safety)

  action firstCopyFailure = begin(Interrupted).then(openStage).then(writeTwo)

  run retryCopiesEveryCurrentMatchInNewOrderTest = init.then(firstCopyFailure).then(restart(Rebuilt))
    .then(openStage).then(writeTwo).then(copyNext)
    .expect(s.result == Staged and attempted == [Gamma, Alpha, Beta]
      and s.files.get(Alpha) == Copied(12) and s.files.get(Gamma) == Copied(12) and Safety)

  run retryKeepsUnlistedPriorWheelTest = init.then(firstCopyFailure).then(restart(DroppedFailedWheel))
    .then(openStage).then(writeTwo)
    .expect(s.result == Staged and attempted == [Spare, Beta] and s.files.get(Spare) == Copied(12)
      and s.files.get(Gamma) == Previous(15) and s.files.get(Alpha) == Copied(16) and Safety)

  run retryWithoutMatchesLeavesPriorOutputsTest = init.then(firstCopyFailure).then(restart(NoMatchesOnRetry))
    .then(openStage)
    .expect(s.result == Staged and attempted == [] and s.files.get(Gamma) == Previous(15) and Safety)

  run laterTransferErrorPreservesWheelTest = init.then(firstCopyFailure).then(restart(InterruptedAgain))
    .then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: TransferError }) and attempted == [Beta, Gamma]
      and s.files.get(Gamma) == Previous(15) and s.files.get(Alpha) == Copied(16) and Safety)

  run missingRetrySourcePreservesSelectedDestinationTest = init.then(firstCopyFailure).then(restart(GoneOnRetry))
    .then(openStage).then(copyNext)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: SourceMissing }) and attempted == [Gamma]
      and s.files.get(Gamma) == Previous(15) and s.files.get(Beta) == Absent and Safety)

  run rejectedRetryPreservesPreviousArchiveAndWheelsTest = init.then(firstCopyFailure).then(restart(RejectedRetry))
    .then(openStage)
    .expect(s.result == ArchiveFailed and s.archiveResult == RetainedPrior and s.archive == ArchiveReady
      and not(s.scanned) and s.files.get(Gamma) == Previous(15) and Safety)

  run retryArchiveBodyErrorKeepsArchiveAndWheelsTest = init.then(firstCopyFailure).then(restart(IncompleteRetryArchive))
    .then(openStage)
    .expect(s.result == ArchiveFailed and s.archiveResult == PartialArchive and s.archive == ArchiveReady
      and not(s.scanned) and s.files.get(Gamma) == Previous(15) and Safety)

  run retryAfterArchiveFailureCanStageWheelsTest = init.then(begin(FailedBody)).then(openStage).then(restart(Rebuilt))
    .then(openStage).then(writeTwo).then(copyNext)
    .expect(s.result == Staged and s.archive == ArchiveReady and attempted == [Gamma, Alpha, Beta] and Safety)

  action onlyPartialWheel = begin(OnlyPartialWheel).then(openStage).then(copyNext)

  run failedStagingSkipsAssemblyTest = init.then(onlyPartialWheel)
    .expect(validateStage(s, Set(Gamma), Gamma, false) == ValidationSkipped and Safety)

  run keptCompatibleWheelCausesCountErrorTest = init.then(firstCopyFailure).then(restart(ReplacementOnRetry))
    .then(openStage).then(copyNext)
    .expect(validateStage(s, Set(Alpha, Gamma), Alpha, true) == WrongWheelCount and Safety)

  run keptOtherVersionIsExtraTest = init.then(firstCopyFailure).then(restart(ReplacementOnRetry))
    .then(openStage).then(copyNext)
    .expect(validateStage(s, Set(Alpha), Alpha, false) == ExtraAsset and Safety)

  run emptyRetryCannotAdmitAnInterruptedWheelTest = init.then(onlyPartialWheel).then(restart(NoMatchesOnRetry))
    .then(openStage)
    .expect(validateStage(s, Set(Gamma), Gamma, false) == WrongWheelCount and Safety)

  run directoryWithMatchingNameFailsAtWheelReadTest = init.then(begin(OnlyMatchingDirectory)).then(openStage)
    .expect(validateStage(s, Set(Beta), Beta, true) == UnreadableWheel and Safety)

  run zeroLengthFailsAfterReportMatchTest = init.then(begin(OnlyEmptyWheel)).then(openStage).then(copyNext)
    .expect(validateStage(s, Set(Gamma), Gamma, true) == EmptyAsset and Safety)

  run reportMismatchPrecedesZeroLengthTest = init.then(begin(OnlyEmptyWheel)).then(openStage).then(copyNext)
    .expect(validateStage(s, Set(Gamma), Gamma, false) == ReportMismatch and Safety)

  run repairedWheelCanProduceManifestTest = init.then(onlyPartialWheel).then(restart(RepairOnRetry))
    .then(openStage).then(copyNext)
    .expect(validateStage(s, Set(Gamma), Gamma, true) == ManifestReady and Safety)

  run lateTransferErrorDoesNotMakeMatchingWheelAvailableTest = init.then(begin(OnlyFullWheelWithError))
    .then(openStage).then(copyNext).then(restart(NoMatchesOnRetry)).then(openStage)
    .expect(validateStage(s, Set(Gamma), Gamma, true) == WrongWheelCount and Safety)

  run stagingAfterArchiveErrorViolatesSafetyTest = init.then(begin(FailedClose))
    .then(stageAfterArchiveErrorStep).expect(not(Safety))

  run aShortCopyWithSuccessStatusPreservesPriorBytesTest = init
    .then(begin(ShortCopyCase)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: ContentChanged }) and
      s.files.get(Gamma) == Previous(15) and s.completed == [Alpha] and Safety)

  run aSameSizeChangeStopsBeforeTheNextWheelAndAllowsRetryTest = init
    .then(begin(SameSizeChangeCase)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: ContentChanged }) and
      s.files.get(Gamma) == Previous(15) and attempted == [Alpha, Gamma] and Safety)
    .then(restart(RepairOnRetry)).then(openStage).then(copyNext)
    .expect(s.result == Staged and s.files.get(Gamma) == Copied(12) and
      s.files.get(Alpha) == Copied(16) and Safety)

  run trustingASuccessfulTransferAcceptsChangedBytesTest = init
    .then(begin(SameSizeChangeCase)).then(openStage).then(trustsChangedCopyStep).then(trustsChangedCopyStep)
    .expect(s.files.get(Gamma) == Changed(16) and not(Safety))
}
