module ReportStoredReadTest {
  import ReportStoredRead.* from "./report_stored_read"

  run exactEofAtBothBoundariesTest = init
    .then(begin(2, true, 2)).then(pull(4, Available(2))).then(pull(4, Available(0)))
    .expect(s.outcome == Eof and s.readBytes == 2 and s.hashBytes == 2 and s.delivered == 2)

  run growthWinsAtBothBoundariesTest = init
    .then(begin(2, true, 2)).then(pull(4, Available(2))).then(pull(4, Available(4)))
    .expect(s.outcome == Grew and s.readBytes == 3 and s.hashBytes == 2 and s.delivered == 2)

  run aggregateProbeIsHashedButWithheldTest = init
    .then(begin(4, true, 2)).then(pull(4, Available(4))).then(pull(4, Available(4)))
    .expect(s.outcome == StoredLimit and s.readBytes == 3 and s.hashBytes == 3 and s.delivered == 2)

  run shrinkWinsAtAggregateBoundaryTest = init
    .then(begin(4, true, 2)).then(pull(4, Available(2))).then(pull(4, Available(0)))
    .expect(s.outcome == Shrank and s.snapshot == 2 and s.credit == 0)

  run emptyRequestDoesNotProbeTest = init
    .then(begin(4, true, 0)).then(pull(0, Available(4)))
    .expect(s.outcome == EmptyRequest and s.readBytes == 0 and s.snapshot == 4)

  run shortReadAndInterruptCanContinueTest = init
    .then(begin(2, true, 2)).then(pull(4, Available(1))).then(pull(4, Interrupted))
    .expect(s.outcome == Retry and s.credit == 1 and s.snapshot == 1)
    .then(pull(4, Available(1))).then(pull(4, Available(0))).expect(s.outcome == Eof)

  run ioFailureAtZeroCreditTest = init
    .then(begin(2, true, 0)).then(pull(4, IoFailure))
    .expect(s.outcome == IoError and s.credit == 0 and s.readBytes == 0)

  run unmeteredReadStillChecksSnapshotTest = init
    .then(begin(2, false, 0)).then(pull(4, Available(4))).then(pull(4, Available(4)))
    .expect(s.outcome == Grew and s.hashBytes == 2 and s.delivered == 2)

  run negativeAvailabilityIsDisabledTest = init
    .then(begin(2, true, 2)).then(pull(4, Available(-1)).fail())
}
