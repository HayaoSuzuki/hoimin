module database_isolation_test {
  import database_isolation.* from "./database_isolation"
  import managed_environment as M from "./managed_environment"

  action baseline = provision(true).then(start(0, false)).then(finish(0, Pass))
  action ready = baseline.then(restore(0, true, false))
  action pair = ready.then(start(0, false)).then(start(1, false))
  action timeout = ready.then(start(0, false)).then(finish(0, Expired))

  run independentReadsTest = init.then(pair).expect(overlap and Safety)
    .then(finish(1, Detected)).then(restore(1, true, false)).then(start(1, false))
    .then(finish(0, Pass)).expect(kills == 1 and Safety)

  run sharedOverwriteTest = init.then(ready).then(start(0, false))
    .then(start(1, true)).expect(not(privateReads))
    .then(finish(0, Pass)).expect(contaminated and not(Safety))

  run staleBaselineTest = init.then(baseline).then(restore(0, true, true))
    .then(start(0, false)).expect(contaminated and not(Safety))

  run timeoutNeedsResetTest = init.then(timeout).expect(interrupted and Safety)
    .then(restore(0, true, false)).then(start(0, false)).expect(Safety)

  run skippedTimeoutResetTest = init.then(timeout).then(restore(0, true, true))
    .then(start(0, false)).expect(contaminated and not(Safety))

  run noProvisionTest = init.then(provision(false))
    .expect(failed and phase == Stopping and kills == 0 and Safety)

  run failedBaselineTest = init.then(provision(true)).then(start(0, false))
    .then(finish(0, Detected)).expect(phase == Stopping and kills == 0 and Safety)

  run noBaselineResetTest = init.then(baseline).then(restore(0, false, false))
    .expect(quarantined and kills == 0 and Safety)

  run noReuseTest = init.then(pair).then(finish(0, Pass))
    .then(restore(0, false, false)).expect(quarantined and cancelling and kills == 0)
    .then(drain(1)).then(dispose(true)).expect(phase == Cleaned and Safety)

  run cancelledTest = init.then(pair).then(stop).then(drain(0))
    .expect(cancelling and Safety).then(drain(1)).then(dispose(false))
    .expect(phase == Leaked and kills == 0 and Safety)

  run reverseReturnsTest = init.then(6.reps(_ => overlapStep)).expect(overlap and Safety)
    .then(4.reps(_ => overlapStep)).expect(phase == Cleaned and kills == 1 and Safety)
  run resetAndLeakTest = init.then(8.reps(_ => resetFailureStep)).expect(quarantined and cancelling)
    .then(2.reps(_ => resetFailureStep))
    .expect(phase == Leaked and kills == 0 and Safety)
  run restoreUnderReaderTest = init.then(7.reps(_ => timeoutRetryStep))
    .expect(interrupted and slots.get(1) == Reading and Safety)
    .then(timeoutRetryStep).expect(fresh and cells.get(1) == 1)
    .then(timeoutRetryStep).expect(overlap and Safety)
    .then(4.reps(_ => timeoutRetryStep)).expect(phase == Cleaned and kills == 1 and Safety)
  run baselineTimeoutTest = init.then(provision(true)).then(start(0, false))
    .then(finish(0, Expired)).expect(interrupted and phase == Stopping and kills == 0 and Safety)
    .then(restore(0, true, false).fail())
  run prematureDisposeTest = init.then(8.reps(_ => resetFailureStep)).then(dispose(true).fail())

  // Compare the common schedule. Preallocated cells wait during a
  // first creation. A baseline commit still awaits its first restore
  // when the managed pool can already accept a different worker.
  action hold = all {
    phase' = phase, slots' = slots, cells' = cells, contaminated' = contaminated,
    failed' = failed, kills' = kills
  }
  def matches(w: int): bool = {
    val t = M::s.slot.get(w)
    val cell = slots.get(w)
    any {
      t == M::Running and cell == Reading,
      t == M::Dirty and cell == Dirty,
      t == M::Expired and cell == TimedOut,
      t == M::Resetting and needsReset(cell),
      t == M::Quarantined and cell == Retired,
      Set(M::Unused, M::Creating, M::Ready).contains(t) and cell == Ready,
      Set(M::Destroying, M::Done, M::Leaked).contains(t) and (cell == Retired or needsReset(cell))
    }
  }
  val aligned = all {
    Safety, M::Safety, kills == M::s.kills, workers.forall(w => matches(w)),
    phase == Testing implies M::s.phase == M::Testing,
    phase == Stopping implies M::s.phase == M::Stopping or M::s.phase == M::Drained,
    released iff M::settled, released implies ((phase == Cleaned) iff M::clean)
  }
  action managedBaseline = all { init, M::init }
    .then(all { provision(true), M::reserve(0) })
    .then(all { hold, M::prepared(0, true, false) })
    .then(all { start(0, false), M::launch(0) }).expect(aligned)
    .then(all { finish(0, Pass), M::finish(0, M::Pass) }).expect(aligned)
  action managedReset(w: int): bool = all { hold, M::reserve(w) }
    .expect(aligned).then(all { restore(w, true, false), M::prepared(w, true, false) })
    .expect(aligned)
  action newPeer = all { hold, M::reserve(1) }.then(all { hold, M::prepared(1, true, false) })
  action bothReady = managedBaseline.then(managedReset(0)).then(newPeer).expect(aligned)
  action bothReading = bothReady.then(all { start(0, false), M::launch(0) })
    .then(all { start(1, false), M::launch(1) }).expect(aligned and overlap)
  action releaseBoth(ok: bool): bool = all { hold, M::drain }
    .then(all { hold, M::destroy(1) }).then(all { hold, M::destroy(0) })
    .then(all { hold, M::disposed(0, true) }).expect(aligned and not(released))
    .then(all { dispose(ok), M::disposed(1, ok) }).expect(aligned and released)

  run managedRetryTest = bothReading
    .then(all { finish(0, Expired), M::finish(0, M::Timeout) }).expect(aligned and interrupted)
    .then(managedReset(0)).then(all { start(0, false), M::launch(0) }).expect(aligned and overlap)
    .then(all { finish(0, Detected), M::finish(0, M::Fail) }).expect(aligned and kills == 1)
    .then(all { stop, M::stop }).then(all { drain(1), M::reap(1) }).expect(aligned)
    .then(releaseBoth(true))
  run managedResetFailureTest = bothReading
    .then(all { finish(0, Pass), M::finish(0, M::Pass) }).then(all { hold, M::reserve(0) })
    .then(all { restore(0, false, false), M::prepared(0, false, false) })
    .expect(aligned and cancelling and quarantined)
    .then(all { drain(1), M::reap(1) }).then(releaseBoth(false))

  run swappedWorkerTest = bothReady.then(all { start(1, false), M::launch(0) })
    .expect(Safety and M::Safety and not(aligned))
  run hiddenTimeoutTest = bothReading.then(all { finish(1, Pass), M::finish(1, M::Timeout) })
    .expect(Safety and M::Safety and not(aligned))
  run falseSeedTest = managedBaseline.then(all { hold, M::reserve(0) })
    .then(all { restore(0, true, true), M::prepared(0, true, false) })
    .expect(M::Safety and not(fresh) and not(aligned))
  run earlyPeerTest = managedBaseline.then(newPeer).then(all { hold, M::launch(1) })
    .expect(Safety and M::Safety and not(aligned))
    .then(all { start(1, false), M::s' = M::s }.fail())
}
