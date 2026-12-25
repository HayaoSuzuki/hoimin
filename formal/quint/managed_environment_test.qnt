module managed_environment_test {
  import managed_environment.* from "./managed_environment"
  import ReportModel(ALLOW_EARLY_FINISH = false) as R from "./report"
  action begin(w: int): bool = reserve(w).then(prepared(w, true, false)).then(launch(w))
  action base = begin(0).then(finish(0, Pass))
  action pair = base.then(begin(0)).then(begin(1))

  run metadataTest = init.then(pair).expect(overlap and workers.forall(w => validView(w, false)))
  run cwdLeakTest = init.then(pair).expect(workers.forall(w => not(validView(w, true))))
  run lazyTest = init.expect(not(settled)).then(stop).expect(not(settled))
    .then(drain).expect(s.creates.get(0) == 0 and clean and settled and Safety)
  run singleSettlementTest = init.then(base).then(stop).then(drain).expect(not(settled))
    .then(destroy(0)).expect(outstanding == 0 and not(settled))
    .then(disposed(0, false)).expect(partlyUsed and settled and leaked and not(clean) and Safety)
  run singleRemovalTest = init.then(7.reps(_ => baselineTimeoutStep))
    .expect(partlyUsed and clean and not(s.passed) and s.kills == 0 and Safety)
  run missingPeerReceiptTest = init.then(pair).then(stop).then(reap(1)).then(reap(0)).then(drain)
    .then(destroy(1)).then(destroy(0)).then(disposed(0, true))
    .expect(outstanding == 0 and not(settled) and not(clean) and Safety)
  run parallelTest = init.then(pair).expect(overlap and Safety)
    .then(finish(1, Fail)).then(finish(0, Pass)).expect(s.kills == 1 and Safety)
  run baselineFailTest = init.then(begin(0)).then(finish(0, Fail)).then(drain)
    .expect(not(detected) and Safety)
  run failedBaselineCleanupTest = init.then(4.reps(_ => baselineFailureStep))
    .expect(baselineFailure and not(detected) and Safety)
    .then(3.reps(_ => baselineFailureStep)).expect(released and outstanding == 0 and Safety)
  run expiredBaselineCleanupTest = init.then(4.reps(_ => baselineTimeoutStep))
    .expect(baselineTimeout and not(detected) and Safety)
    .then(3.reps(_ => baselineTimeoutStep)).expect(released and outstanding == 0 and Safety)
  run noPeerOnBaselineFailureTest = init.then(begin(0)).then(finish(0, Fail)).then(reserve(1).fail())
  run noResetOnBaselineTimeoutTest = init.then(begin(0)).then(finish(0, Timeout)).then(reserve(0).fail())
  run baselineMemoryTest = init.then(4.reps(_ => baselineMemoryStep))
    .expect(memoryLimited and not(s.passed) and s.phase == Stopping and Safety)
    .then(reserve(1).fail())
  run baselineProcessTest = init.then(4.reps(_ => baselineProcessStep))
    .expect(processLimited and not(s.passed) and s.phase == Stopping and Safety)
    .then(reserve(0).fail())
  run repeatedLeaseTest = init.then(base)
    .then(8.reps(_ => begin(0).then(finish(0, Fail)).then(begin(0)).then(finish(0, Timeout))))
    .expect(s.kills == 8 and s.creates.get(0) == 1 and outstanding == 1 and Safety)
    .then(stop).then(drain).then(destroy(0)).then(disposed(0, true)).expect(clean and Safety)
  run doubleResetTest = init.then(base).then(reserve(0)).then(reserve(0).fail())
  run retiredAfterReuseTest = init.then(base).then(begin(0)).then(stop).then(reap(0))
    .expect(quarantined and Safety).then(reserve(0).fail())

  run limitNeedsResetTest = init.then(base).then(begin(0)).then(finish(0, HitMemoryLimit))
    .then(launch(0).fail())

  run limitReuseTest = init.then(base).then(begin(0)).then(finish(0, HitMemoryLimit))
    .expect(memoryLimited and s.kills == 0 and s.nonzero == 0 and Safety)
    .then(begin(0)).then(finish(0, HitProcessLimit))
    .expect(processLimited and s.kills == 0 and s.nonzero == 0 and Safety)
    .then(begin(0)).then(finish(0, Fail)).expect(s.kills == 1 and s.creates.get(0) == 1 and Safety)
  run lateLimitTest = init.then(pair).then(stop).then(finish(1, HitMemoryLimit))
    .then(finish(0, HitProcessLimit)).expect(s.late == 2 and s.kills == 0 and quiet and Safety)
    .then(drain).then(destroy(0)).then(destroy(1)).then(disposed(1, true)).then(disposed(0, true))
    .expect(clean and Safety)
  run prematureTestingTest = init.then(begin(0)).then(finish(0, Fail))
    .then(s' = s.with("phase", Testing)).expect(not(Safety))
  run createFailTest = init.then(reserve(0)).then(prepared(0, false, false))
    .expect(partial and not(detected)).then(drain).then(destroy(0)).then(disposed(0, true))
    .expect(released and Safety)
  run timeoutTest = init.then(base).then(begin(0)).then(finish(0, Timeout))
    .expect(interrupted).then(reserve(0)).expect(s.slot.get(0) == Resetting)
    .then(prepared(0, true, false)).then(launch(0)).expect(Safety)
  run staleTest = init.then(base).then(reserve(0)).then(prepared(0, true, true))
    .then(launch(0)).expect(not(Safety))
  run resetFailTest = init.then(pair).then(finish(0, Pass)).then(reserve(0))
    .then(prepared(0, false, false)).expect(quarantined and cancelling and Safety)
    .then(reap(1)).then(drain).then(destroy(0)).then(destroy(1))
    .then(disposed(1, false)).then(disposed(0, true))
    .expect(leaked and released and s.errors == 2 and not(detected) and Safety)
  run stopCreatingTest = init.then(reserve(0)).then(stop).expect(cancelling)
    .then(reap(0)).then(drain).then(destroy(0)).expect(Safety)
  run stopReadyTest = init.then(reserve(0)).then(prepared(0, true, false))
    .then(stop).then(reap(0)).then(drain).then(destroy(0)).expect(Safety)
  run stopBothTest = init.then(pair).then(stop).then(reap(0)).expect(cancelling)
    .then(reap(1)).then(drain).then(destroy(0)).then(destroy(1)).expect(Safety)

  action failedReset = base.then(begin(1)).then(reserve(0)).then(prepared(0, false, false))
  run peerDrainTest = init.then(failedReset).expect(failureWithPeer and outstanding == 2 and Safety)
    .then(drain.fail())
  run earlyDestroyTest = init.then(failedReset).then(destroy(0).fail())
  run readyAtStopTest = init.then(base).then(reserve(1)).then(prepared(1, true, false))
    .then(stop).expect(peerBlocked and Safety).then(launch(1).fail())
  run duplicateDestroyTest = init.then(failedReset).then(reap(1)).then(drain)
    .then(destroy(0)).then(disposed(0, false)).then(destroy(0).fail())
  run peerFailureTest = init.then(9.reps(_ => peerFailureStep))
    .expect(failureWithPeer and Safety).then(6.reps(_ => peerFailureStep))
    .expect(settled and released and leaked and s.errors == 2 and Safety)
  run peerResetTest = init.then(11.reps(_ => peerResetStep))
    .expect(failureWithPeer and active == 1 and outstanding == 2 and Safety)
    .then(peerResetStep).expect(peerErrors and quiet and Safety)
    .then(5.reps(_ => peerResetStep)).expect(settled and s.errors == 3 and Safety)
  run lateExitTest = init.then(10.reps(_ => lateExitStep))
    .expect(lateExit and not(detected) and s.unscored == 1 and Safety)
    .then(5.reps(_ => lateExitStep)).expect(settled and Safety)
  run latePassTest = init.then(begin(0)).then(stop).then(finish(0, Pass))
    .expect(lateExit and not(s.passed) and not(baselineFailure) and Safety).then(reserve(1).fail())
  run lateTimeoutTest = init.then(pair).then(finish(0, Fail)).then(stop).then(finish(1, Timeout))
    .expect(interrupted and lateExit and s.kills == 1 and Safety).then(reserve(1).fail())
  run duplicateReturnTest = init.then(failedReset).then(finish(1, Pass)).then(reap(1).fail())
  run countLateExitTest = init.then(failedReset).then(finish(1, Fail))
    .then(s' = s.with("kills", 1)).expect(not(Safety))

  // Registry seal blocks new claims. An owned reservation still makes
  // two independent process admission checks even if its waiter left.
  type Signal = Permit | CancelToken | CloseGate | Deadline
  var control: { sealed: bool, signal: Signal, waiting: bool }
  action registered = all {
    init, control' = { sealed: false, signal: Permit, waiting: true }
  }
  action keep = control' = control
  action seal = all { s' = s, control' = control.with("sealed", true) }
  action detach = all { s' = s, control' = control.with("waiting", false) }
  action deny(signal: Signal): bool = all { s' = s, control' = control.with("signal", signal) }
  action claim = all { not(control.sealed), reserve(0), keep }
  action hook = all { prepared(0, control.signal == Permit, false), keep }
  action testEntry = if (control.signal == Permit) all { launch(0), keep }
    else all { stop, keep }.then(all { reap(0), keep })
  action held = registered.then(claim).then(seal)
  run sealBeforePollTest = registered.then(seal).then(claim.fail())
  run sealedOwnerTest = held.then(hook).then(detach).then(testEntry)
    .expect(started and control.sealed and not(control.waiting) and Safety)
    .then(all { finish(0, Pass), keep }).then(claim.fail())
  run sealedHookDeniedTest = held.then(deny(CloseGate)).then(hook)
    .expect(partial and quiet and outstanding == 1 and Safety)
  run gateAfterHookTest = held.then(hook).then(deny(CloseGate)).then(testEntry)
    .expect(quarantined and quiet and Safety)
  run tokenAfterHookTest = held.then(hook).then(deny(CancelToken)).then(testEntry)
    .expect(quarantined and quiet and Safety)
  run expiryAfterHookTest = held.then(hook).then(deny(Deadline)).then(testEntry)
    .expect(quarantined and quiet and Safety)
  run stalePermissionTest = held.then(hook).then(deny(Deadline))
    .then(all { launch(0), keep }).expect(started and control.signal != Permit)

  // The scheduler has stopped. An unpolled task has no busy lease
  // but still owns a lifecycle registration until the future drops.
  type Guard = Submitted | Detached | Closing | Released
  type Poll = {guard: Guard, sawIdle: bool}
  var observer: Poll
  action startPoll(g: Guard): bool = all {
    init, observer' = {guard: g, sawIdle: false}
  }
  action keepPoll = observer' = observer
  action stoppedPool(g: Guard): bool = startPoll(g)
    .then(4.reps(_ => all { baselineStep, keepPoll })).then(all { stop, keepPoll })
  action loadTasks = all {
    s' = s, observer' = observer.with("sawIdle", observer.guard == Released)
  }
  action releaseGuard = all {
    s' = s, observer' = observer.with("guard", Released)
  }
  def funded(now: int, deadline: int, reread: bool): bool = all {
    now < deadline, quiet, waiting > 0,
    if (reread) observer.guard == Released else observer.sawIdle
  }
  run droppedBetweenReadsTest = stoppedPool(Submitted)
    .then(loadTasks).then(releaseGuard)
    .expect(quiet and not(funded(0, 1, false)) and funded(0, 1, true))
    .then(loadTasks).expect(not(funded(1, 1, false)) and funded(0, 1, false))
    .then(all { drain, keepPoll })
    .then(all { destroy(0), keepPoll }).then(all { disposed(0, true), keepPoll }).expect(clean and Safety)
  run noLeaseAtDropTest = startPoll(Submitted).then(all { stop, keepPoll })
    .then(loadTasks).then(releaseGuard).then(loadTasks)
    .expect(observer.sawIdle and not(funded(0, 1, false))).then(all { drain, keepPoll }).expect(clean and Safety)
  run detachedOwnerTest = stoppedPool(Detached).then(loadTasks)
    .expect(not(funded(0, 1, false))).then(releaseGuard).then(loadTasks)
    .expect(funded(0, 1, false))
  run destructorStillLiveTest = stoppedPool(Closing).then(loadTasks)
    .expect(not(funded(0, 1, false))).then(releaseGuard).then(loadTasks)
    .expect(funded(0, 1, false))

  // Completion observes two sticky flags while its own registration is
  // still live. Only shutdown waits for the whole supervisor to go idle.
  type Loss = NoLoss | LostReap | LostJoin
  type TestEnd = Zero | Nonzero | Expiry | Memory | ProcessLimit | Cancelled
  pure def reusableLease(t: TestEnd, complete: bool, first: Set[Loss], second: Set[Loss]): bool =
    complete and t != Cancelled and not(first.contains(LostReap)) and not(second.contains(LostJoin))
  pure def failures(l: Loss): Set[Loss] = if (l == NoLoss) Set() else Set(l)
  pure def readsSafe(swap: bool, stale: bool): bool =
    Set(NoLoss, LostReap, LostJoin).forall(a =>
      Set(NoLoss, LostReap, LostJoin).forall(b => {
        val initialLoss = failures(a)
        val laterLoss = initialLoss.union(failures(b))
        val accepted = reusableLease(Nonzero, true,
          if (swap) laterLoss else initialLoss, if (swap or stale) initialLoss else laterLoss)
        accepted iff (a == NoLoss and b != LostJoin)
      }))
  run orderedFlagsTest = init
    .expect(readsSafe(false, false))
    .expect(not(readsSafe(true, false)) and not(readsSafe(false, true)))
    .expect(Set(Zero, Nonzero, Expiry, Memory, ProcessLimit, Cancelled).forall(t =>
      not(reusableLease(t, false, Set(), Set())) and (reusableLease(t, true, Set(), Set()) iff t != Cancelled)))
  action deliverResult(w: int, first: Set[Loss], second: Set[Loss]): bool =
    if (reusableLease(Nonzero, true, first, second)) finish(w, Fail)
    else stop.then(reap(w))
  run lostReapAfterReadTest = init.then(base).then(begin(0))
    .then(deliverResult(0, Set(), Set(LostReap))).expect(s.kills == 1 and Safety)
    .then(begin(0)).then(deliverResult(0, Set(LostReap), Set(LostReap)))
    .expect(quarantined and s.kills == 1 and Safety).then(reserve(0).fail())
  run lostJoinBeforeReadTest = init.then(base).then(begin(1))
    .then(deliverResult(1, Set(), Set(LostJoin)))
    .expect(quarantined and s.kills == 0 and Safety).then(reserve(1).fail())

  // At these cuts each worker is assigned one distinct candidate.
  // Announce before launch and publish after return. These schedules
  // assume confirmed disposal before the final successful report.
  action keepReport = all {
    R::phase' = R::phase, R::runId' = R::runId, R::last' = R::last,
    R::active' = R::active, R::seen' = R::seen, R::op' = R::op,
    R::eventRun' = R::eventRun, R::mutant' = R::mutant,
    R::mutantSequence' = R::mutantSequence, R::sequence' = R::sequence,
    R::result' = R::result, R::detail' = R::detail
  }
  val consistentReport = all {
    Safety, R::Safety, R::result == "ok",
    R::active == workers.filter(w => busy(s.slot.get(w))).map(w => { id: w, seq: w + 1 }),
    R::phase == 2 implies settled
  }
  action reportBase = all { init, R::init }
    .then(all { reserve(0), R::dispatchEvent("run_start", 0, 0, 0, 1) })
    .then(all { prepared(0, true, false), keepReport })
    .then(all { launch(0), keepReport })
    .then(all { finish(0, Pass), R::dispatchEvent("diagnostic", 0, 0, 0, 2) })
    .expect(consistentReport)
  action notice(kind: str, w: int): bool =
    R::dispatchEvent(kind, 0, w, w + 1, R::last + 1)
  action announce(w: int): bool = all { reserve(w), notice("mutant_start", w) }
    .expect(consistentReport)
    .then(all { prepared(w, true, false), keepReport })
    .then(all { launch(w), keepReport }).expect(consistentReport)
  action announcements(first: int): bool =
    reportBase.then(announce(first)).then(announce(1-first)).expect(overlap)
  action returnedTo(w: int, target: int): bool = all {
    finish(w, if (w == 0) Pass else Fail), notice("mutant_finish", target)
  }
  action returns(first: int): bool = returnedTo(first, first).expect(consistentReport)
    .then(returnedTo(1-first, 1-first)).expect(consistentReport and s.kills == 1)
  action reportDone = all { stop, keepReport }.then(all { drain, keepReport })
    .then(all { destroy(0), keepReport }).then(all { destroy(1), keepReport })
    .then(all { disposed(1, true), keepReport }).then(all { disposed(0, true), keepReport })
    .then(all { s' = s, notice("run_finish", 0) })
    .expect(consistentReport and R::phase == 2 and clean)

  run forwardNoticesTest = announcements(0).then(returns(0)).then(reportDone)
  run reverseNoticesTest = announcements(1).then(returns(1)).then(reportDone)
  run reversedCompletionsTest = announcements(0).then(returns(1)).then(reportDone)
  run reversedAnnouncementsTest = announcements(1).then(returns(0)).then(reportDone)
  run wrongReportWorkerTest = announcements(1).then(returnedTo(0, 1))
    .expect(Safety and R::Safety and R::result == "ok" and not(consistentReport))
  run missingReportCleanupTest = announcements(1).then(returns(0))
    .then(all { s' = s, notice("run_finish", 0) })
    .expect(Safety and R::Safety and R::phase == 2 and not(consistentReport))
  run resetClosureTest = reportBase
    .then(all { reserve(0), notice("mutant_start", 0) }).expect(consistentReport)
    .then(all { prepared(0, false, false), notice("mutant_finish", 0) })
    .expect(quarantined and consistentReport and s.kills == 0)

  // Negative control: a local-only drain ignores the running peer.
  run localDrainTest = init.then(failedReset)
    .then(s' = s.with("phase", Drained)).expect(not(Safety))
}
