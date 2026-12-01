module ReportStagingBudgetTest {
  import ReportStagingBudgetModel(LIMITS = { decoded: 3, stored: 3, owned: 6, reserve: 2 }).*
    from "./report_staging_budget"

  run decodedLimitStopsBeforeFeedingEncoderTest = init
    .then(feed(LIMITS.decoded)).then(feed(1))
    .expect(s.error == DecodedLimit and s.decoded == LIMITS.decoded and s.staged == 0)

  run storedLimitIncludesEncoderFinalizationBytesTest = init
    .then(reserve(2, enough, false)).then(settle(2, true))
    .then(reserve(1, enough, false)).then(settle(1, true))
    .then(reserve(1, enough, false))
    .expect(s.error == StoredLimit and s.staged == LIMITS.stored and s.pending.bytes == 0)

  run destinationReserveUsesDestinationFilesystemTest = init
    .then(reserve(1, lowDestination, false))
    .expect(rejectedDestination and s.pending.bytes == 0 and s.staged == 0)

  run missingDestinationReadingPreventsWriteTest = init
    .then(reserve(1, unavailable, false))
    .expect(s.error == CapacityUnknown and s.pending.bytes == 0)

  run peerReservationCountsAgainstDestinationReserveTest = init
    .then(reserve(1, pendingDestination, false))
    .expect(rejectedDestination and s.pending.bytes == 0)

  run archiveSharesOwnedBudgetWithWorkersTest = init
    .then(reserve(2, busyRun, false))
    .expect(s.error == OwnedLimit and s.pending.bytes == 0)

  run exactReserveAndOwnershipThresholdsAreAllowedTest = init
    .then(reserve(1, { ...busyRun, destinationFree: 3 }, false)).then(settle(1, true))
    .expect(s.staged == 1 and s.phase == Writing and Safety)

  run failedWriteRetainsOnlyActualBytesTest = init
    .then(reserve(2, enough, false)).then(settle(1, false))
    .expect(s.error == IoError and s.staged == 1 and s.pending.bytes == 0)
    .then(cleanup).expect(s.staged == 0)

  run cancellationKeepsActiveReservationUntilSettlementTest = init
    .then(reserve(2, enough, false)).then(cancel)
    .expect(s.phase == Stopping and s.pending.bytes == 2 and s.staged == 0)
    .then(settle(1, false)).expect(keptCancelledPrefix and s.pending.bytes == 0)
    .then(cleanup).expect(s.staged == 0 and Safety)

  run cleanupCannotReleaseAWriteStillInProgressTest = init
    .then(reserve(2, enough, false)).then(cancel).then(cleanup.fail())

  run publicationTransfersOwnershipWithoutDeletingBytesTest = init
    .then(reserve(2, enough, false)).then(settle(2, true)).then(observePublication)
    .expect(s.phase == Published and s.staged == 0 and s.published == 2 and Safety)
}
