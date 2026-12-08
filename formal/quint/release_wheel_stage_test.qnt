module ReleaseWheelStageTest {
  import ReleaseWheelStage.* from "./release_wheel_stage"

  action openStage = buildArchive(false)
  action writeTwo = copyNext.then(copyNext)

  run missingWheelDirectoryIsAnEmptySelectionTest = init.then(begin(Empty)).then(openStage)
    .expect(s.result == Staged and s.scanned and attempted == [] and Safety)

  run allWheelsUseTheEnumeratedOrderTest = init.then(begin(All)).then(openStage).then(writeTwo).then(copyNext)
    .expect(s.result == Staged and attempted == [Gamma, Alpha, Beta]
      and s.files.get(Spare) == Previous(15) and Safety)

  run incompleteArchiveSkipsWheelStagingTest = init.then(begin(FailedBody)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archive == PartialArchive and not(s.scanned) and Safety)

  run lateCloseErrorAlsoSkipsWheelStagingTest = init.then(begin(FailedClose)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archive == LateArchiveError and not(s.scanned) and Safety)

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

  run copyErrorLeavesNewPrefixTest = init.then(begin(Interrupted)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Gamma, issue: TransferError }) and attempted == [Alpha, Gamma]
      and s.files.get(Gamma) == Copied(4) and s.files.get(Beta) == Absent and Safety)

  run enumerationChangeMovesTheCompletedPrefixTest = init.then(begin(Reordered)).then(openStage).then(writeTwo)
    .expect(attempted == [Beta, Gamma] and s.files.get(Beta) == Copied(15)
      and s.files.get(Alpha) == Absent and Safety)

  run fullCopyCanStillReportAnErrorTest = init.then(begin(FullWritten)).then(openStage).then(writeTwo)
    .expect(s.result == WheelFailed({ wheel: Beta, issue: TransferError })
      and s.files.get(Beta) == Copied(15) and Safety)

  run errorBeforeAnyDataCreatesEmptyDestinationTest = init.then(begin(ZeroWritten)).then(openStage).then(copyNext)
    .expect(s.result == WheelFailed({ wheel: Alpha, issue: TransferError })
      and s.files.get(Alpha) == Copied(0) and Safety)

  run archiveRejectionPreservesPriorArchiveAndWheelsTest = init.then(begin(UnchangedArchive)).then(openStage)
    .expect(s.result == ArchiveFailed and s.archive == RetainedPrior and not(s.scanned) and Safety)
}
