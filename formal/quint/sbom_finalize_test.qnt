module SbomFinalizeTest {
  import SbomFinalize.* from "./sbom_finalize"

  action checkedA = take(event(A, WriteFile(Valid))).then(take(event(A, Validate)))
  action checkedB = take(event(B, WriteFile(Valid))).then(take(event(B, Validate)))
  action movedA = take(event(A, Replace(true)))
  action cleanupA = take(event(A, Unlink(true)))
  action movedB = take(event(B, Replace(true)))
  action cleanupB = take(event(B, Unlink(true)))
  action overlap = checkedA.then(checkedB).then(movedA).then(cleanupA).then(movedB).then(cleanupB)

  run sharedPathPublishesOtherValidatedDocumentTest = init.then(start(Shared)).then(overlap)
    .expect(finalA.outcome == Published and finalA.checked == file(A, true)
      and finalA.moved == file(B, true) and finalB.outcome == MissingCandidate
      and s.published == file(B, true) and not(Binding) and Safety)

  run privatePathsKeepValidationBindingTest = init.then(start(PrivatePaths)).then(overlap)
    .expect(finalA.outcome == Published and finalB.outcome == Published
      and finalA.moved == file(A, true) and s.published == file(B, true) and Binding and Safety)

  run sharedPathCanPublishInvalidDocumentTest = init.then(start(Shared)).then(checkedA)
    .then(take(event(B, WriteFile(Invalid)))).then(movedA).then(cleanupA)
    .then(take(event(B, Validate))).then(cleanupB)
    .expect(finalA.outcome == Published and s.published == file(B, false)
      and finalB.outcome == MissingCandidate and not(Binding) and Safety)

  run lateCleanupCanRemoveOtherCandidateTest = init.then(start(Shared)).then(checkedA).then(movedA)
    .then(take(event(B, WriteFile(Valid)))).then(cleanupA)
    .then(take(event(B, Validate))).then(cleanupB)
    .expect(finalA.outcome == Published and finalB.outcome == MissingCandidate
      and s.published == file(A, true) and Binding and Safety)

  run cleanupFailureCanFollowVisiblePublishTest = init.then(start(Shared)).then(checkedA).then(movedA)
    .then(take(event(A, Unlink(false))))
    .expect(finalA.outcome == CleanupFailed and s.published == file(A, true) and Safety)

  run lateCleanupFailurePreservesLastPublicationTest = init.then(start(PrivatePaths))
    .then(checkedA).then(movedA).then(checkedB).then(movedB)
    .then(take(event(A, Unlink(false)))).then(cleanupB)
    .expect(finalA.outcome == CleanupFailed and finalB.outcome == Published
      and finalA.moved == file(A, true) and s.published == file(B, true) and Binding and Safety)

  run refusedReplacementPreservesOtherCandidateTest = init.then(start(PrivatePaths))
    .then(checkedA).then(checkedB).then(take(event(B, Replace(false)))).then(cleanupB)
    .expect(finalB.outcome == RenameFailed and s.candidates.get(A) == file(A, true))
    .then(movedA).then(cleanupA)
    .expect(finalA.outcome == Published and s.published == file(A, true) and Binding and Safety)
}
