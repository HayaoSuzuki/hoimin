module environment_backend_test {
  import environment_backend.* from "./environment_backend"
  import environment_orphan as O from "./environment_orphan"

  val closed = all { b.done == 2, b.attempts == 2, b.misses == 1, not(owns), Safety }
  run missingEntryTest = init.then(first.length().reps(_ => entryLossStep))
    .expect(O::retryPeer and O::idleMissing and mayClose)
    .then(close.length().reps(_ => entryLossStep)).expect(closed)
  run missingJoinTest = init.then(blocked.length().reps(_ => joinLossStep))
    .expect(O::blocked and mayClose and O::pending(1))
    .then(close.length().reps(_ => joinLossStep)).expect(closed and O::pending(1))
  run bothRetryTest = init.then((both.length() + close.length()).reps(_ => entryControlStep))
    .expect(closed and O::finalReports and O::workers.forall(i => O::slot(i).registered == 2))
  run peerRetryTest = init.then((second.length() + close.length()).reps(_ => joinControlStep))
    .expect(closed and O::finalReports and O::slot(0).registered == 1)
  action past = init.then(expired.length().reps(_ => cutoffStep))
    .expect(expiredGrant and not(mayClose) and Safety)
  run sameDeadlineTest = past.then(queue(false).fail())
  run renewedTest = past.then(queue(true)).expect(not(Safety))
    .then(begin).then(drop).then(enter).then(grant).then(launch(1))
    .expect(detached and O::slot(1).starts == 1)
  run afterExpiryTest = past.then(17.reps(_ => cutoffStep)).expect(closed and O::finalReports)
  run liveTest = init.then(grant).then(queue(false).fail())
  run skipScanTest = init.then(queue(false).fail())
  action queued = init.then(blocked.length().reps(_ => joinLossStep)).then(queue(false))
  run expiredInQueueTest = queued.then(expire).expect(late and Safety).then(begin.fail())
  action cancelled = queued.then(drop).expect(b.attempts == 0 and heldAfterCancel and Safety)
  run cancelledTest = cancelled.then(discard).expect(b.phase == Free and b.discards == 1 and Safety)
    .then(enter).then(queue(false)).then(begin).then(release).expect(b.done == 1 and Safety)
  run noQueuedStartTest = cancelled.then(begin.fail())
  run retainsPermitTest = cancelled.then(enter).then(queue(false).fail())
  run forgottenClosureTest = queued.then(forgetQueued).expect(not(Safety))
  run doubleDiscardTest = cancelled.then(discard).then(discard.fail())
  val retriedOnce = all {
    b.done == 1, b.submissions == 2, b.discards == 1, ranAfterDiscard,
    O::blocked, O::pending(1), not(owns), Safety
  }
  run cancelMissTest = init.then((blocked.length() + 4).reps(_ => cancelCloseStep))
    .expect(blockedByCancel and Safety)
    .then(5.reps(_ => cancelCloseStep)).expect(retriedOnce and waited)
  run expiredMissTest = init.then((blocked.length() + 5).reps(_ => expiryCloseStep))
    .expect(blockedByCancel and Safety)
    .then(5.reps(_ => expiryCloseStep)).expect(retriedOnce and waited)
  run freedInTimeTest = init.then((blocked.length() + 7).reps(_ => freedCloseStep))
    .expect(retriedOnce and not(waited))
  action overlap = queued.then(begin).then(drop).then(enter).expect(detached and mayClose and Safety)
  run busyTest = overlap.then(queue(false).fail())
  run forgetTest = overlap.then(miss(true)).expect(not(Safety))
  run acquiredAfterReleaseTest = overlap.then(release).then(queue(false)).then(begin).then(release)
    .expect(retried and not(waited) and Safety)
  run peerPassedClockTest = init.then(grant).then(returned(0)).then(launch(1))
    .then(all { O::finish(1, true), keep }).expect(expiredGrant and Safety).then(queue(false).fail())
}
