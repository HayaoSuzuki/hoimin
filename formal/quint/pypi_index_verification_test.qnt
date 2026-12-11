module PyPIIndexVerificationTest {
  import PyPIIndexVerification.* from "./pypi_index_verification"

  run verifyOriginalTest = init.then(metadata(Original)).then(download(Original))
    .then(provenance(Original)).expect(s.result == Verified and Safety)

  run metadata404BeforeFirstReadTest = init.then(retry404).then(replaceStaged(Replacement))
    .then(metadata(Replacement)).then(download(Replacement)).then(provenance(Replacement))
    .expect(s.result == Verified and s.firstRead == Replacement and Safety)

  run replacementBodyConflictsWithMetadataTest = init.then(metadata(Original))
    .then(replaceStaged(Replacement)).then(download(Replacement))
    .expect(s.result == DownloadMismatch and Safety)

  run replacementSubjectConflictsWithMetadataTest = init.then(metadata(Original))
    .then(download(Original)).then(replaceStaged(Replacement)).then(provenance(Replacement))
    .expect(s.result == SubjectMismatch and Safety)

  run localReplacementDoesNotChangeValidSubjectTest = init.then(metadata(Original))
    .then(download(Original)).then(replaceStaged(Replacement)).then(provenance(Original))
    .expect(s.result == Verified and Safety)

  run retryRejectsReplacementMetadataTest = init.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadata(Replacement))
    .expect(s.result == InventoryMismatch and Safety)

  run retryCanVerifyOriginalFromScratchTest = init.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadata(Original))
    .then(download(Original)).then(provenance(Original)).expect(s.result == Verified and Safety)

  run historicalRereadViolatesSafetyTest = init.then(metadata(Original))
    .then(replaceStaged(Replacement)).then(downloadWithPolicy(Replacement, true))
    .then(provenanceWithPolicy(Replacement, true)).expect(s.result == Verified and not(Safety))

  run rehashAfterRetryViolatesSafetyTest = init.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadataWithPolicy(Replacement, true))
    .then(download(Replacement)).then(provenance(Replacement)).expect(s.result == Verified and not(Safety))
}
