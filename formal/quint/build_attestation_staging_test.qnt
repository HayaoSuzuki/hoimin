module BuildAttestationStagingTest {
  import BuildAttestationStaging.* from "./build_attestation_staging"

  action verifyAll = verifyWheel(1, true).then(verifyWheel(2, true)).then(verifyWheel(3, true))
  action verified = start.then(verifyAll)
  action fullCopy = claim(true)
    .then(copy(1, Copied)).then(copy(2, Copied)).then(copy(3, Copied))
    .then(copy(4, Copied)).then(copy(5, Copied)).then(copy(6, Copied))
  action prepareUpload = verifyAll.then(fullCopy).then(finishCopy(true))
    .then(cleanup(true)).then(writeOutputs(true))

  run invalidCandidateLeavesOutputAbsentTest = init.then(start)
    .then(verifyWheel(1, true)).then(verifyWheel(2, false)).then(cleanup(true))
    .expect(s.target == Absent and s.failure == ValidationFailed and Safety)

  run invalidCandidateLeavesContendersOutputIntactTest = init.then(start).then(contend)
    .then(verifyWheel(1, false)).then(cleanup(true))
    .expect(s.target == Foreign and s.failure == ValidationFailed and Safety)

  run sameNameWonDuringVerificationTest = init.then(verified).then(contend).then(claim(true)).then(cleanup(true))
    .expect(s.target == Foreign and s.failure == ClaimFailed and Safety)

  run partialOutputIsDiscardedAfterOtherCopiesFinishTest = init.then(verified).then(claim(true))
    .then(copy(1, FailedWithPrefix))
    .then(copy(2, Copied)).then(copy(3, Copied)).then(copy(4, Copied)).then(copy(5, Copied))
    .then(copy(6, Copied)).then(finishCopy(true))
    .expect(s.phase == Discarding and s.entries.get(1) == Prefix and s.entries.get(6) == Complete)
    .then(discard(true)).then(cleanup(true))
    .expect(s.failure == CopyFailed and s.target == Absent and Safety)
    .then(start).then(prepareUpload).then(upload(Accepted))
    .expect(indexEligible and fullBytes and Safety)

  run directoryAttributesCanFailAfterAllBytesExistTest = init.then(verified).then(fullCopy)
    .then(finishCopy(false)).expect(s.phase == Discarding and fullBytes)
    .then(discard(true)).then(cleanup(true))
    .expect(s.failure == CopyFailed and s.target == Absent and Safety)
    .then(writeOutputs(true).fail())

  run cleanupFailureDoesNotAuthorizeTheArtifactTest = init.then(verified).then(fullCopy)
    .then(finishCopy(true)).then(cleanup(false))
    .expect(s.failure == CleanupFailed and fullBytes and Safety)

  run cleanupMayFailAfterInterruptedCopyTest = init.then(verified).then(claim(true))
    .then(copy(1, Copied)).then(interruptCopy).then(discard(true)).then(cleanup(false))
    .expect(s.failure == CleanupFailed and s.target == Absent and Safety)

  run discardFailureLeavesTheClaimedOutputTest = init.then(verified).then(claim(true))
    .then(copy(1, FailedWithPrefix)).then(interruptCopy).then(discard(false)).then(cleanup(true))
    .expect(s.failure == DiscardFailed and s.target == Owned and s.entries.get(1) == Prefix and Safety)
    .then(start).expect(s.failure == AlreadyExists and s.target == Owned and Safety)

  run failedOutputsPreventTheArtifactStepTest = init.then(verified).then(fullCopy)
    .then(finishCopy(true)).then(cleanup(true)).then(writeOutputs(false))
    .expect(s.failure == OutputFailed and fullBytes and Safety)
    .then(upload(Accepted).fail())

  run acceptedArtifactWithoutJobReceiptCannotEnableIndexJobsTest = init.then(verified)
    .then(fullCopy).then(finishCopy(true)).then(cleanup(true)).then(writeOutputs(true))
    .then(upload(StoredWithoutReply))
    .expect(s.stored and not(indexEligible) and s.failure == UploadFailed and Safety)

  run onlyACompletedPreparationEnablesIndexJobsTest = init.then(verified).then(fullCopy)
    .then(finishCopy(true)).then(cleanup(true)).then(writeOutputs(true)).then(upload(Accepted))
    .expect(s.stored and indexEligible and fullBytes and Safety)

  run newerAttemptCanUploadAfterLostReceiptTest = init.then(start).then(prepareUpload)
    .then(upload(StoredWithoutReply)).then(retryJob).then(prepareUpload).then(upload(Accepted))
    .expect(indexEligible and Safety)

  run reusingThePriorAttemptNameConflictsWithRetainedArtifactTest = init
    .then(start).then(prepareUpload).then(upload(StoredWithoutReply))
    .then(retryWithName(true)).expect(not(Safety))
    .then(prepareUpload).then(upload(Accepted))
    .expect(s.failure == ArtifactConflict and not(indexEligible))
}
