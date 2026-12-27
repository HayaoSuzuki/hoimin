module environment_disposal_test {
  import environment_disposal.* from "./environment_disposal"
  import environment_disposal_report.* from "./environment_disposal_report"
  import managed_environment as Pool from "./managed_environment"

  // Each negative control bypasses exactly one admission condition.
  action skipEvidence = all { s.batches == 0, submitPending }
  action reuseGrant = all { quiet, intact, submitPending }

  // Feed the two owed workers from an actual stopped pool into disposal.
  // Cutoffs leave the abstract destroy available. Rejection consumes
  // it without a child launch. Only a complete success certifies removal.
  var pool: Pool::State
  action transfer = all {
    Pool::Safety, workers.forall(w => Pool::canDestroy(Pool::s, w)), pool' = Pool::s, init
  }
  val emptySelection = workers.forall(w => not(Pool::canDestroy(pool, w)))
  val complete = workers.forall(w => Set(Pool::Done, Pool::Leaked).contains(pool.slot.get(w)))
  val clean = workers.forall(w => pool.slot.get(w) == Pool::Done)
  val aligned = Safety and (complete iff (not(pending) and not(busy))) and
    (clean iff issues == Set()) and workers.forall(w => {
    val phase = s.slots.get(w).phase
    val slot = pool.slot.get(w)
    all {
      Set(Owed, Registered).contains(phase) iff Pool::canDestroy(pool, w),
      pool.destroys.get(w) == (if (phase == Rejected) 1 else s.slots.get(w).launches),
      (phase == Running) iff (slot == Pool::Destroying),
      (phase == Removed) iff (slot == Pool::Done),
      s.slots.get(w).failed iff (slot == Pool::Leaked)
    }
  })
  action keepPool = pool' = pool
  action spend(w: int): bool = all { Pool::canDestroy(pool, w), pool' = Pool::destroying(pool, w) }
  action expireFirst = all { cutoff(0), keepPool }
  action pairInit = all { Pool::init, pool' = Pool::initial }
  action peer = all { Pool::lateExitStep, keepPool }
  action fromPeers = pairInit.then(10.reps(_ => peer)).then(all { Pool::drain, keepPool })
    .then(transfer).then(all { begin, keepPool }).then(all { drain, keepPool })
    .then(all { reap, keepPool }).then(all { register, keepPool })
  run transferTest = fromPeers.expect(aligned).then(expireFirst).expect(aligned)
    .then(all { rejectBeforeSpawn(1), Pool::canDestroy(pool, 1),
      pool' = Pool::receipt(Pool::destroying(pool, 1), 1, false) }).expect(aligned)
    .then(all { leave, keepPool })
    .then(all { begin, keepPool }).then(all { register, keepPool }).expect(aligned)
    .then(all { launch(0), spend(0) }).expect(aligned)
    .then(all { finish(0, Removed), pool' = Pool::receipt(pool, 0, true) }).expect(aligned)
  run prematureTransferTest = pairInit.then(9.reps(_ => peer)).then(transfer.fail())
  run unusedPeerTest = pairInit.then(5.reps(_ => all { Pool::baselineTimeoutStep, keepPool }))
    .then(transfer.fail())
  run lostRetryTest = fromPeers.then(all { cutoff(0), spend(0) }).expect(not(aligned))
  action bothLive = fromPeers.then(all { launch(1), spend(1) }).then(all { launch(0), spend(0) })
  action publish(w: int, result: Phase): bool = all {
    finish(w, result), pool' = Pool::receipt(pool, w, result == Removed)
  }
  run emptySelectionTest = bothLive.expect(emptySelection and not(complete) and aligned)
    .then(all { ownerTimeout, keepPool }).then(publish(0, Removed))
    .expect(emptySelection and not(complete) and aligned)
    .then(publish(1, Unknown)).expect(emptySelection and complete and not(clean) and aligned)
  run allRemovedTest = bothLive.then(publish(1, Removed)).then(publish(0, Removed))
    .expect(emptySelection and complete and clean and aligned)
  run swappedWorkerTest = bothLive.then(all {
    finish(1, Failed), pool' = Pool::receipt(pool, 0, false)
  }).expect(not(aligned))

  action start = begin.then(drain).then(reap).then(register)
  pure val stale = {worker: 0, valid: true, cancelled: true, closed: true, deadline: 0}
  pure val firstHook = refresh(stale, 2)
  pure val retryHook = refresh(firstHook.with("cancelled", true), 4)
  run freshAdmissionTest = init.then(start).then(leave).then(admitHook(firstHook, 1, 2, true))
    .expect(pending and s.cutoffs == 1 and Safety)
    .then(rejectBeforeSpawn(1)).then(begin).then(register)
    .then(admitHook(retryHook, 3, 3, true)).then(finish(0, Removed))
    .expect(s.grants == 2 and s.slots.get(0).launches == 1 and localWork == 0 and Safety)
  run validationOrderTest = init.then(start)
    .then(admitHook(firstHook.with("valid", false), 2, 2, false))
    .then(admitHook(firstHook.with("worker", 1).with("valid", false), 1, 2, false))
    .expect(issues == Set((0, Owed), (1, Rejected)) and Safety)
  run staleInputsTest = init.expect(all {
    decision(retryHook, 3, 3, true) == Running,
    decision(retryHook.with("cancelled", true), 3, 3, true) == Rejected,
    decision(retryHook.with("closed", true), 3, 3, true) == Rejected,
    decision(firstHook, 3, 3, true) == Owed,
    decision(retryHook, 3, 3, false) == Rejected
  })

  // One registry walk against the atomic grant in s. A task may start
  // as soon as its own command is registered. Reading or publishing a
  // receipt takes the same mutex as the walk.
  var walk: {left: Set[int], phase: int -> Phase}
  action openWalk = all {
    register,
    walk' = {left: workers, phase: workers.mapBy(w => s.slots.get(w).phase)}
  }
  action visit(w: int): bool = all {
    walk.left.contains(w), s' = s,
    walk' = {left: walk.left.exclude(Set(w)), phase: walk.phase.setBy(w,
      p => if (p == Owed) Registered else p)}
  }
  action startEarly(w: int): bool = all {
    walk.phase.get(w) == Registered, launch(w),
    walk' = walk.with("phase", walk.phase.set(w, Running))
  }
  action readWalk(ignoreLock: bool): bool = all {
    walk.left == Set() or ignoreLock, poll, walk' = walk
  }
  action publishEarly(w: int): bool = all {
    walk.left == Set(), finish(w, Failed),
    walk' = walk.with("phase", walk.phase.set(w, Failed))
  }
  val sameReport = workers.forall(w => issue(walk.phase.get(w)) == s.last.get(w))
  action walkInit = all { init, walk' = {left: Set(), phase: workers.mapBy(_ => Owed)} }
  action partialWalk = walkInit.then(all { begin, walk' = walk })
    .then(all { reap, walk' = walk }).then(all { drain, walk' = walk })
    .then(openWalk).then(visit(0))
  run splitGrantTest = partialWalk.then(startEarly(0)).then(all { loseOutput, walk' = walk })
    .then(visit(1)).then(readWalk(false)).expect(sameReport and s.lostOutput and Safety)
    .then(publishEarly(0)).then(readWalk(false)).expect(sameReport and reportedMixed and Safety)
  run tornReadTest = partialWalk.then(readWalk(true)).expect(not(sameReport))
  run lockedReadTest = partialWalk.then(readWalk(false).fail())
  run lockedPublicationTest = partialWalk.then(startEarly(0)).then(publishEarly(0).fail())
  run unvisitedWorkerTest = partialWalk.then(startEarly(1).fail())

  run noRetryAfterReapLossTest = init.then(10.reps(_ => reapLossStep))
    .expect(blockedRetry and s.lostReap and Safety).then(register.fail())
  run noRetryAfterOutputLossTest = init.then(10.reps(_ => outputLossStep))
    .expect(blockedRetry and s.lostOutput and Safety).then(register.fail())
  run staleGrantTest = init.then(10.reps(_ => outputLossStep))
    .then(skipEvidence).expect(not(Safety))
  run clearAfterLossTest = init.then(start).then(loseReap).then(loseOutput)
    .expect(admittedAfterLoss and canClear and Safety)
    .then(launch(1)).then(launch(0)).then(finish(0, Removed)).then(finish(1, Removed))
    .expect(issues == Set() and not(intact) and localWork == 0 and Safety)
  run blockedByReturnTest = init.then(start).then(loseOutput).then(cutoff(1))
    .expect(not(canSettle) and not(canClear) and busy and Safety)
    .then(launch(0)).then(finish(0, Removed)).then(leave).then(begin)
    .expect(issues == Set((1, Owed)) and blockedRetry and not(canSettle) and Safety)
  run bestPossibleReportTest = init.then(start).then(cutoff(1))
    .then(launch(0)).then(finish(0, Incomplete))
    .expect(canSettle and not(canClear) and Safety)
    .then(leave).then(begin).then(register).then(launch(1)).then(finish(1, Removed))
    .expect(issues == Set((0, Incomplete)) and localWork == 0 and not(canClear) and Safety)
  run admittedPeerTest = init.then(start).then(loseOutput).then(loseReap)
    .then(launch(0)).then(finish(0, Removed)).then(cutoff(1)).then(leave).then(begin)
    .expect(blockedRetry and s.lostReap and s.lostOutput and Safety)
  run newOwnerWithEvidenceTest = init.then(start).then(ownerTimeout)
    .then(cutoff(0)).then(cutoff(1)).then(begin).then(register)
    .expect(intact and busy and retry and Safety)
  val remaining = workers.fold(0, (n, w) => {
    val p = s.slots.get(w).phase
    n + (if (p == Owed) 3 else if (p == Registered) 2 else if (p == Running) 1 else 0)
  })
  action retryCycle = register.then(cutoff(0)).then(cutoff(1)).then(leave).then(begin)
  run singleCutoffBoundTest = init.then(start).then(cutoff(1)).then(launch(0))
    .then(ownerTimeout).then(begin).then(poll).then(finish(0, Unknown))
    .expect(s.grants == 1 and s.cutoffs == 1 and localWork == 2 and Safety)
    .then(register).then(launch(1)).then(finish(1, Failed))
    .expect(s.grants == 2 and s.localSteps == 4 and localWork == 0 and Safety)
  run rejectionBalanceTest = init.then(start).then(rejectBeforeSpawn(1)).then(rejectBeforeSpawn(0))
    .expect(localWork == 0 and s.localSteps == 2 and rejected == 2 and Safety)
  run doubleGrantTest = init.then(start).then(s' = s.with("grants", 2)).expect(not(balance))
  run timeoutAsCutoffTest = init.then(start).then(ownerTimeout)
    .then(s' = s.with("cutoffs", 1)).expect(not(balance))
  run rejectionAsLaunchTest = init.then(start).then(rejectBeforeSpawn(1))
    .then(s' = s.with("localSteps", 2)).expect(not(balance))
  // Polling has no fixed upper bound. A long gap is compatible with
  // progress, while polling alone never submits a pending command.
  run pollPlateauTest = init.then(begin).then(reap).then(drain)
    .then(32.reps(_ => poll)).expect(s.grants == 0 and s.cutoffs == 0 and localWork == 4)
    .then(register).then(launch(0)).then(32.reps(_ => poll))
    .expect(s.polls == 64 and localWork == 3 and Safety)
    .then(finish(0, Unknown)).then(rejectBeforeSpawn(1))
    .then(32.reps(_ => poll)).expect(localWork == 0 and not(pending) and not(busy) and Safety)
  run lostEvidencePlateauTest = init.then(10.reps(_ => outputLossStep))
    .then(16.reps(_ => poll.then(leave).then(begin)))
    .expect(blockedRetry and s.grants == 1 and s.cutoffs == 1 and localWork == 2 and Safety)
    .then(register.fail())

  run repeatedCutoffTest = init.then(begin).then(reap).then(drain)
    .then(6.reps(_ => retryCycle)).expect(remaining == 6 and pending and not(busy) and Safety)
    .expect(s.grants == 6 and s.cutoffs == 12 and s.localSteps == 0 and localWork == 4)
    .expect(workers.forall(w => s.slots.get(w).registrations == 6 and s.slots.get(w).launches == 0))
    .then(register).expect(remaining == 4)
    .then(launch(0)).expect(remaining == 3).then(finish(0, Failed)).expect(remaining == 2)
    .then(launch(1)).expect(remaining == 1).then(finish(1, Removed))
    .expect(remaining == 0 and not(pending) and not(busy) and mixed and Safety)
  run progressAfterDetachTest = init.then(start).then(launch(0)).then(cutoff(1)).then(leave)
    .expect(remaining == 4 and lostWaiter and Safety).then(finish(0, TimedOut))
    .then(begin).then(register).expect(remaining == 2)
    .then(launch(1)).then(finish(1, Removed))
    .expect(remaining == 0 and issues == Set((0, TimedOut)) and Safety)
  run pendingIsNotLostTest = init.then(start).then(launch(0)).then(finish(0, Unknown))
    .expect(issues == Set((0, Unknown), (1, Awaiting)) and Safety)
    .expect(not(faithful(s.slots, Set((0, Unknown), (1, Unknown)))))

  run noOwnerPollTest = init.then(poll.fail())
  run noGrantFromPollTest = init.then(start).then(cutoff(0)).then(cutoff(1)).then(poll)
    .expect(awaitingNextOwner and s.last == Map(0 -> Owed, 1 -> Owed) and Safety)
    .then(register.fail())
  run pollBeforeSubmitTest = init.then(begin).then(poll).then(drain).then(reap).then(register)
    .expect(s.owner and busy and s.batches == 1 and s.polls == 1 and Safety)
  run pollFailureTest = init.then(start).then(capture(true)).expect(not(Safety))
  run pollStepTest = init.then(5.reps(_ => pollStep))
    .expect(s.last == Map(0 -> Awaiting, 1 -> Awaiting) and busy and s.owner and Safety)
    .then(3.reps(_ => pollStep)).expect(sincePublished and s.last.get(0) == Awaiting and Safety)
    .then(pollStep).expect(reportedMixed and s.slots.get(1).launches == 0 and Safety)
    .then(2.reps(_ => pollStep)).expect(reportedMixed and s.slots.get(1).launches == 1 and Safety)
    .then(4.reps(_ => pollStep))
    .expect(s.last == Map(0 -> Failed, 1 -> Unknown) and s.polls == 6 and s.observed and Safety)

  run idleTimeoutTest = init.then(begin).then(ownerTimeout.fail())
  run noOwnerTimeoutTest = init.then(start).then(leave).then(ownerTimeout.fail())
  run ownerTimeoutTest = init.then(start).then(cutoff(0)).then(poll)
    .expect(s.owner and s.batches == 1 and s.polls == 1 and s.timeouts == 0)
    .then(ownerTimeout)
    .expect(lostWaiter and s.last == Map(0 -> Owed, 1 -> Awaiting) and s.batches == 0 and Safety)
    .then(begin).expect(pending and busy and s.batches == 0).then(register.fail())
  run latePublicationTest = init.then(start).then(launch(0)).then(rejectBeforeSpawn(1))
    .then(ownerTimeout).expect(s.last == Map(0 -> Awaiting, 1 -> Rejected) and Safety)
    .then(begin).then(ownerTimeout).then(finish(0, Failed))
    .expect(repeatedTimeout and sincePublished and not(pending) and Safety)
    .then(begin).then(register.fail())
  run ownerHandoffTest = init.then(7.reps(_ => handoffStep))
    .expect(lostWaiter and reportedMixed and not(pending) and s.cutoffs == 0 and Safety)
    .then(2.reps(_ => handoffStep))
    .expect(repeatedTimeout and s.last == Map(0 -> Failed, 1 -> Awaiting) and busy and Safety)
    .then(handoffStep).expect(not(busy) and pending and s.last.get(1) == Awaiting and Safety)
    .then(2.reps(_ => handoffStep))
    .expect(s.slots.get(0).registrations == 1 and s.slots.get(1).registrations == 2 and Safety)
    .then(3.reps(_ => handoffStep))
    .expect(s.observed and issues == Set((0, Failed)) and Safety)
    .expect(workers.forall(w => s.slots.get(w).launches == 1))

  run noProofTest = init.then(begin).then(drain).then(skipEvidence).expect(not(Safety))
  run noOutputTest = init.then(begin).then(reap).then(skipEvidence).expect(not(Safety))
  run sameOwnerRetryTest = init.then(start).then(cutoff(0)).then(cutoff(1))
    .expect(quiet and not(busy) and s.owner).then(register.fail())
  run peerStillBusyTest = init.then(start).then(cutoff(0)).then(leave)
    .then(begin).then(register.fail())
  run reusedGrantTest = init.then(start).then(cutoff(0)).then(cutoff(1))
    .expect(awaitingNextOwner and Safety).then(reuseGrant).expect(not(Safety))
  run partialRetryTest = init.then(7.reps(_ => partialRetryStep))
    .expect(awaitingNextOwner and issues == Set((0, Owed), (1, Failed)) and Safety)
    .then(4.reps(_ => partialRetryStep)).expect(retainedPeer and lostWaiter and Safety)
    .then(4.reps(_ => partialRetryStep))
    .expect(retryWithDetach and s.observed and issues == Set((1, Failed)) and Safety)
  run rejectionTest = init.then(6.reps(_ => rejectionStep))
    .expect(issues == Set((0, Rejected), (1, Owed)) and awaitingNextOwner and Safety)
    .then(3.reps(_ => rejectionStep)).expect(rejectedPeer and Safety)
    .then(6.reps(_ => rejectionStep))
    .expect(s.observed and not(pending) and rejectedAfterRetry and Safety)
    .expect(s.slots.get(0).registrations == 1 and s.slots.get(1).registrations == 3)
    .expect(workers.forall(w => s.slots.get(w).launches == 0 and issues.contains((w, Rejected))))
    .then(begin).then(register.fail())
  run rejectedLaunchTest = init.then(start).then(rejectBeforeSpawn(0)).then(launch(0).fail())
  run rejectedCutoffTest = init.then(start).then(rejectBeforeSpawn(0)).then(cutoff(0).fail())
  run lateRejectionTest = init.then(start).then(launch(0)).then(rejectBeforeSpawn(0).fail())
  run rejectedAndLostTest = init.then(start).then(rejectBeforeSpawn(0))
    .then(launch(1)).then(finish(1, Unknown)).then(observe(false)).then(begin).then(observe(false))
    .expect(issues == Set((0, Rejected), (1, Unknown)) and Safety)
    .expect(not(faithful(s.slots, Set((0, Owed), (1, Unknown)))))
    .expect(not(faithful(s.slots, Set((0, Unknown), (1, Unknown)))))

  run lostReceiptTest = init.then(start).then(launch(1)).then(finish(1, Unknown))
    .then(cutoff(0)).then(leave).then(begin).then(register)
    .expect(s.slots.get(1).phase == Unknown and s.slots.get(1).registrations == 1 and Safety)
    .then(launch(1).fail())
  run retryTest = init.then(start).then(cutoff(0)).then(launch(1)).then(finish(1, Removed))
    .then(observe(false)).then(begin).then(register).expect(retry and Safety)
    .then(launch(0)).then(finish(0, Failed)).then(observe(false)).expect(mixed and Safety)
  run cancellationTest = init.then(start).then(launch(0)).then(leave).expect(lostWaiter and Safety)
    .then(finish(0, Unknown)).then(cutoff(1)).then(begin).then(observe(false))
    .then(begin).then(register).then(launch(1)).then(finish(1, Removed))
    .then(observe(false)).expect(mixed and retained and Safety)
  run forgetTest = init.then(start).then(launch(0)).then(finish(0, Failed))
    .then(cutoff(1)).then(observe(true)).expect(not(Safety))
  run causesTest = init.then(start).then(launch(0)).then(launch(1)).then(leave)
    .then(finish(1, TimedOut)).then(finish(0, Failed)).then(begin).then(observe(false))
    .expect(differentCauses and Safety)
    .then(begin).then(observe(false)).expect(differentCauses and Safety)
    .expect(not(faithful(s.slots, Set((0, Failed), (1, Unknown)))))
    .expect(not(faithful(s.slots, Set((1, Failed), (0, TimedOut)))))
  run incompleteTest = init.then(start).then(launch(0)).then(finish(0, Incomplete))
    .then(cutoff(1)).then(observe(false)).expect(issues == Set((0, Incomplete), (1, Owed)) and Safety)
  run partialTest = init.then(start).then(launch(0)).then(finish(0, Removed))
    .then(cutoff(1)).then(observe(false)).expect(partialCutoff and Safety)
    .then(begin).then(register).then(launch(1)).then(finish(1, Removed))
    .then(observe(false)).expect(issues == Set() and Safety)
  run historyTest = init.then(start).then(launch(0)).then(launch(1)).then(leave)
    .then(incompleteHook(1, Failed)).then(incompleteHook(0, Failed))
    .then(begin).then(observe(false)).expect(bothIncomplete and Safety)
    .expect(preserves(false) and not(preserves(true)))
    .expect(routes(true, true, false) == (false, false, true))
    .expect(routes(true, true, true) == (true, false, false))
    .expect(routes(true, false, true) == (false, true, false))
    .expect(routes(true, false, false) == (false, false, true))
    .expect(routes(false, false, true) == (false, false, false))
  run pipePairTest = init.then(start).then(launch(0)).then(launch(1))
    .then(incompleteHook(0, Failed)).then(incompleteHook(1, Failed)).then(observe(false))
    .expect(bothIncomplete and Safety and issues == Set((0, Incomplete), (1, Incomplete)))
    .expect(canRemove(workers, workers, false) and not(canRemove(Set(1), workers, false)))
    .expect(collectorSafe(false) and not(collectorSafe(true)))

  // Keep the actual worker/cause pairs across refresh and dispatch.
  type Snapshot = Set[(int, Phase)]
  type Report = (Batch, Snapshot)
  pure def replaceIssues(r: Report, latest: Snapshot, overwrite: bool): Report =
    if (r._1.effect == 0 or overwrite) (r._1.with("held", latest != Set()), latest)
    else r
  pure def acknowledgeReport(r: Report, id: int): Report = {
    val b = settle(r._1, id, false)
    (b, if (b.held) r._2 else Set())
  }
  pure val waiting = Set((0, Awaiting), (1, Awaiting))
  pure val deferred = Set((1, Owed))
  pure val beforeRetry = replaceIssues(({held: true, effect: 0, writes: 0}, waiting), deferred, false)
  pure def sentReport(latest: Snapshot): Report = {
    val r = replaceIssues(beforeRetry, latest, false)
    (send(r._1, 1, false), r._2)
  }
  pure def frozenReport(latest: Snapshot, overwrite: bool): bool = {
    val sent = sentReport(latest)
    val lost = replaceIssues(acknowledgeReport(sent, 2), Set(), overwrite)
    val closed = replaceIssues(acknowledgeReport(sent, 1), waiting, overwrite)
    all {
      lost == ({held: true, effect: 1, writes: 1}, latest),
      send(lost._1, 2, false) == lost._1,
      closed == ({held: false, effect: 1, writes: 1}, Set())
    }
  }
  run refreshToEmptyTest = init.then(start).expect(issues == waiting)
    .then(launch(0)).then(finish(0, Removed)).then(cutoff(1)).then(leave)
    .expect(issues == beforeRetry._2)
    .then(begin).then(register).then(launch(1)).then(finish(1, Removed)).then(observe(false))
    .expect(sentReport(issues) == ({held: false, effect: 0, writes: 0}, Set()))
  run refreshToFailureTest = init.then(start).expect(issues == waiting)
    .then(launch(0)).then(finish(0, Removed)).then(cutoff(1)).then(leave)
    .expect(issues == beforeRetry._2)
    .then(begin).then(register).then(launch(1)).then(finish(1, Failed)).then(observe(false))
    .expect(issues == Set((1, Failed)) and frozenReport(issues, false))
    .expect(not(frozenReport(issues, true)))

  run acknowledgementTest = init
    .expect(deliverySafe(false, false))
    .expect(not(deliverySafe(false, true)))
    .expect(not(deliverySafe(true, false)))
    .expect(uniqueReason(false) and not(uniqueReason(true)))
  pure def oldExit(cancel: bool, lost: bool, archive: bool): int =
    if (archive and cancel) 130 else if (lost) 2 else if (cancel) 130 else 2
  run cancellationExitTest = init.then(start).then(launch(0)).then(finish(0, Failed))
    .expect(oldExit(true, true, false) != oldExit(true, true, true))
    .expect(exitSafe(false) and not(exitSafe(true)))
  run exitPrecedenceTest = init
    .expect(status(resolve([Cleaning, Interrupt])) == 0)
    .expect(status(resolve([Cleaning, Interrupt, ArchiveCancel])) == 130)
    .expect(status(resolve([Cleaning, ArchiveCutoff])) == 4)
    .expect(status(resolve([Cleaning, DestroyError, Write, Ack, ArchiveCutoff])) == 2)
    .expect(status(resolve([Cleaning, DestroyError, Write, NoReply])) == 2)
    .expect(status(resolve([Cleaning, ArchiveError, CloseError])) == 2)
  run independentObserversTest = init
    .expect(projectionSafe(false, false))
    .expect(not(projectionSafe(true, false)))
    .expect(not(projectionSafe(false, true)))
  run handoffTest = init
    .expect(status(handoff(resolve([Interrupt, Cleaning]), Flush, true)) == 2)
    .expect(handoffSafe(false) and not(handoffSafe(true)))
  run cleanupOwnershipTest = init
    .expect(visitsSafe(false) and not(visitsSafe(true)))
  run admissionTest = init
    .expect(admissionSafe(false, false))
    .expect(not(admissionSafe(true, false)))
    .expect(not(admissionSafe(false, true)))
  run refreshTest = init
    .expect(refreshSafe(false))
    .expect(not(refreshSafe(true)))
}
