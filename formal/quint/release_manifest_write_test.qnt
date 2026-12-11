module ReleaseManifestWriteTest {
  import ReleaseManifestWrite.* from "./release_manifest_write"

  action stageFile = prepare.then(openWrite).then(transfer(false)).then(close)
  action commitFile = stageFile.then(publish)
  action interrupted = prepare.then(openWrite).then(transfer(false)).then(discard)
  action recheck = again(Verify(true)).then(prepare).then(read)

  run successfulWriteReplacesPreviousBytesTest = init.then(begin(ReplacePrevious)).then(commitFile)
    .expect(s.result == Written and s.file == full and Safety)

  run directoryCannotBeReplacedWithManifestTest = init.then(begin(IsDirectory)).then(commitFile)
    .expect(s.result == ReplaceFailed and s.file == Directory and Safety)

  run openFailureKeepsPreviousFileTest = init.then(begin(RefusePrevious)).then(prepare).then(openWrite)
    .expect(s.result == OpenFailed and s.file == Previous and Safety)

  run refusedCreationLeavesPathMissingTest = init.then(begin(RefuseMissing)).then(prepare).then(openWrite)
    .expect(s.result == OpenFailed and s.file == Missing and Safety)

  run failureBeforeFirstBytePreservesPreviousFileTest = init.then(begin(ZeroBytes)).then(interrupted)
    .expect(s.result == TransferFailed and s.file == Previous and Safety)

  run verifyReadsPreviousFileAfterInterruptedTransferTest = init.then(begin(SomeBytes)).then(interrupted).then(recheck)
    .expect(s.result == Mismatch and s.file == Previous and s.access == ReadAccess and Safety)

  run transferErrorDiscardsEvenCompleteCandidateTest = init.then(begin(AllBytesWithTransferError)).then(interrupted)
    .expect(s.result == TransferFailed and s.file == Previous and Safety)

  run lateCloseErrorDiscardsCandidateTest = init.then(begin(AllBytesWithCloseError)).then(stageFile)
    .expect(s.result == CloseFailed and s.file == Previous and Safety)

  run shortWriteKeepsCanonicalManifestVerifiableTest = init.then(begin(ShortWrite)).then(interrupted).then(recheck)
    .expect(s.result == Verified and s.file == full and s.access == ReadAccess and Safety)

  run retryPublishesAfterInterruptedTransferTest = init.then(begin(SomeBytes)).then(interrupted)
    .then(again(Replace(Complete))).then(commitFile)
    .expect(s.result == Written and s.file == full and Safety)

  run closingCandidateDoesNotPublishTest = init.then(begin(ReplacePrevious)).then(stageFile)
    .expect(s.phase == Publishing and s.candidate == full and s.file == Previous and Safety)

  run retryPublishesAfterRefusedReplacementTest = init.then(begin(RefuseReplacement)).then(commitFile)
    .expect(s.result == ReplaceFailed and s.file == Previous and Safety)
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
