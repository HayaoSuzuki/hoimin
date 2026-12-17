module database_isolation_test {
  import database_isolation.* from "./database_isolation"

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
}
