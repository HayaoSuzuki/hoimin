module ReleaseManifestWriteTest {
  import ReleaseManifestWrite.* from "./release_manifest_write"

  action commitFile = prepare.then(openWrite(false)).then(transfer).then(close)
  action interrupted = prepare.then(openWrite(false)).then(transfer)
  action recheck = again(Verify(true)).then(prepare).then(read)

  run successfulWriteReplacesPreviousBytesTest = init.then(begin(ReplacePrevious)).then(commitFile)
    .expect(s.result == Written and s.file == full and Safety)

  run directoryCannotBeOpenedAsManifestTest = init.then(begin(IsDirectory)).then(prepare).then(openWrite(false))
    .expect(s.result == OpenFailed and s.file == Directory and Safety)

  run openFailureKeepsPreviousFileTest = init.then(begin(RefusePrevious)).then(prepare).then(openWrite(false))
    .expect(s.result == OpenFailed and s.file == Previous and Safety)

  run refusedCreationLeavesPathMissingTest = init.then(begin(RefuseMissing)).then(prepare).then(openWrite(false))
    .expect(s.result == OpenFailed and s.file == Missing and Safety)

  run failureAfterTruncationCanLeaveEmptyFileTest = init.then(begin(ZeroBytes)).then(interrupted)
    .expect(s.result == TransferFailed and s.file == Prefix(0) and Safety)

  run verifyRejectsInterruptedManifestAndLeavesItIntactTest = init.then(begin(SomeBytes)).then(interrupted).then(recheck)
    .expect(s.result == Mismatch and s.file == Prefix(128) and s.access == ReadAccess and Safety)

  run afterSavingEveryByteTransferCanReportFailureTest = init.then(begin(AllBytesWithTransferError)).then(interrupted)
    .expect(s.result == TransferFailed and s.file == full and Safety)

  run lateCloseErrorCanLeaveValidManifestTest = init.then(begin(AllBytesWithCloseError)).then(commitFile)
    .expect(s.result == CloseFailed and s.file == full and Safety)

  run verifyAcceptsManifestAfterLateCloseErrorTest = init.then(begin(AllBytesWithCloseError)).then(commitFile).then(recheck)
    .expect(s.result == Verified and s.file == full and s.access == ReadAccess and Safety)

  run retryReplacesInterruptedBytesTest = init.then(begin(SomeBytes)).then(interrupted)
    .then(again(Replace(Complete))).then(commitFile)
    .expect(s.result == Written and s.file == full and Safety)

  run verifyRejectsMissingFinalByteTest = init.then(begin(VerifyTruncated)).then(prepare).then(read)
    .expect(s.result == Mismatch and s.file == Prefix(manifestSize - 1) and Safety)

  run verifyRejectsDifferentBytesAtCanonicalSizeTest = init.then(begin(VerifyAltered)).then(prepare).then(read)
    .expect(s.result == Mismatch and s.file == Altered and s.access == ReadAccess and Safety)

  run verifyDoesNotReadDirectoryTest = init.then(begin(VerifyDirectory)).then(prepare)
    .expect(s.result == Mismatch and s.access == Untouched and s.file == Directory and Safety)

  run readErrorKeepsManifestBytesTest = init.then(begin(RefuseRead)).then(prepare).then(read)
    .expect(s.result == ReadFailed and s.file == full and Safety)

  run validationFailurePrecedesWriteFailureTest = init.then(begin(InvalidBeforeWrite)).then(prepare)
    .expect(s.result == ValidationFailed and s.access == Untouched and s.file == Previous and Safety)

  run validationFailurePrecedesReadFailureTest = init.then(begin(InvalidBeforeRead)).then(prepare)
    .expect(s.result == ValidationFailed and s.access == Untouched and s.file == Previous and Safety)
}
