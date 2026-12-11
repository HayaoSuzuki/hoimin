module PyPIIndexVerificationTest {
  import PyPIIndexVerification.* from "./pypi_index_verification"

  action captured = init.then(capture)

  run verifyOriginalTest = captured.then(metadata(Original)).then(download(Original))
    .then(provenance(Original)).expect(s.result == Verified and Safety)

  run metadata404KeepsSnapshotTest = captured.then(retry404).then(replaceStaged(Replacement))
    .then(metadata(Replacement)).expect(s.result == InventoryMismatch and s.firstRead == Original and Safety)

  run originalPublicationAfterMetadata404Test = captured.then(retry404).then(replaceStaged(Replacement))
    .then(metadata(Original)).then(download(Original)).then(provenance(Original))
    .expect(s.result == Verified and Safety)

  run snapshotPrecedesFirstMetadataTest = captured.then(replaceStaged(Replacement))
    .then(metadata(Replacement)).expect(s.result == InventoryMismatch and Safety)

  run capturingAtFirstAvailableMetadataViolatesSafetyTest = captured.then(retry404)
    .then(replaceStaged(Replacement)).then(metadataWithPolicy(Replacement, true))
    .then(download(Replacement)).then(provenance(Replacement))
    .expect(s.result == Verified and not(Safety))

  run replacementBodyConflictsWithMetadataTest = captured.then(metadata(Original))
    .then(replaceStaged(Replacement)).then(download(Replacement))
    .expect(s.result == DownloadMismatch and Safety)

  run replacementSubjectConflictsWithMetadataTest = captured.then(metadata(Original))
    .then(download(Original)).then(replaceStaged(Replacement)).then(provenance(Replacement))
    .expect(s.result == SubjectMismatch and Safety)

  run localReplacementDoesNotChangeValidSubjectTest = captured.then(metadata(Original))
    .then(download(Original)).then(replaceStaged(Replacement)).then(provenance(Original))
    .expect(s.result == Verified and Safety)

  run retryRejectsReplacementMetadataTest = captured.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadata(Replacement))
    .expect(s.result == InventoryMismatch and Safety)

  run retryCanVerifyOriginalFromScratchTest = captured.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadata(Original))
    .then(download(Original)).then(provenance(Original)).expect(s.result == Verified and Safety)

  run historicalRereadViolatesSafetyTest = captured.then(metadata(Original))
    .then(replaceStaged(Replacement)).then(downloadWithPolicy(Replacement, true))
    .then(provenanceWithPolicy(Replacement, true)).expect(s.result == Verified and not(Safety))

  run rehashAfterRetryViolatesSafetyTest = captured.then(metadata(Original)).then(download(Original))
    .then(replaceStaged(Replacement)).then(retry404).then(metadataWithPolicy(Replacement, true))
    .then(download(Replacement)).then(provenance(Replacement)).expect(s.result == Verified and not(Safety))
}
