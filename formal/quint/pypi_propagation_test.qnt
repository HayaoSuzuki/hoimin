module PyPIPropagationTest {
  import PyPIPropagation.* from "./pypi_propagation"

  run publicationMetadata404AllowsInspectUploadTest = init
    .then(begin(Inspect)).then(start(0)).then(complete(MetadataMissing, 0))
    .expect(s.result == Absent and s.attempts == 1 and Safety)

  run wheelOrProvenance404RefusesInspectUploadTest = init
    .then(begin(Inspect)).then(start(0)).then(complete(ResourceMissing, 0))
    .expect(s.result == Failed and s.attempts == 1 and Safety)

  run delayedProvenanceRetriesVerificationTest = init
    .then(begin(Verify)).then(start(0)).then(complete(ResourceMissing, 0))
    .expect(s.phase == Sleeping and s.wakeAfter == 1)
    .then(wake(1)).then(start(1)).then(complete(Valid, 2))
    .expect(s.attempts == 2 and s.result == Verified and Safety)

  run exactDeadlinePreventsAnotherAttemptTest = init
    .then(begin(Verify)).then(start(0)).then(complete(MetadataMissing, 5))
    .expect(s.wakeAfter == 6)
    .then(wake(6)).expect(s.attempts == 1 and s.result == Failed and Safety)

  run requestCanSucceedAfterDeadlineTest = init
    .then(begin(Verify)).then(start(0)).then(complete(Valid, 7))
    .expect(s.attempts == 1 and s.result == Verified and Safety)

  run admittedRetryCanStartAfterDeadlineTest = init
    .then(begin(Verify)).then(start(0)).then(complete(MetadataMissing, 0))
    .then(wake(1)).then(start(7)).then(complete(Valid, 8))
    .expect(s.attempts == 2 and s.result == Verified and s.admittedAt == 1 and Safety)

  run attemptLimitStopsRetryBeforeDeadlineTest = init
    .then(begin(Verify)).then(start(0)).then(complete(MetadataMissing, 0)).then(wake(1))
    .then(start(1)).then(complete(MetadataMissing, 1)).then(wake(3))
    .then(start(3)).then(complete(MetadataMissing, 3))
    .expect(s.wakeAfter == 5 and s.backoff == 2)
    .then(wake(5)).then(start(5)).then(complete(MetadataMissing, 5))
    .expect(s.time == 5 and s.attempts == 4 and s.result == Failed and Safety)

  run invalidPublicationStopsVerificationTest = init
    .then(begin(Verify)).then(start(0)).then(complete(Invalid, 0))
    .expect(s.attempts == 1 and s.result == Failed and Safety)
}
