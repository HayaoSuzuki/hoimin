module environment_orphan_test {
  import environment_orphan.* from "./environment_orphan"

  action paused = init.then(3.reps(_ => entryLossStep))
    .expect(slot(0).issue == Awaiting and pending(1) and active == 1 and not(ready) and Safety)
  run missingEntryTest = paused.then(entryLossStep)
    .expect(slot(0).issue == Awaiting and pending(1) and active == 0 and ready and Safety)
    .then(5.reps(_ => entryLossStep)).expect(retryPeer and idleMissing and Safety)
    .expect(slot(0).starts == 0 and slot(1).starts == 1 and not(mayFinish))
  run lostJoinTest = init.then(5.reps(_ => joinLossStep))
    .expect(slot(0).starts == 1 and pending(1) and blocked and Safety)
    .then(acquire.fail())
  run successfulRetryTest = init.then(11.reps(_ => entryControlStep))
    .expect(finalReports and mayClear and workers.forall(i => slot(i).registered == 2) and Safety)
  run publishedTest = init.then(10.reps(_ => joinControlStep))
    .expect(finalReports and mayClear and slot(0).registered == 1 and slot(1).registered == 2 and Safety)
  run bothLostTest = init.then(submit).then(disappear(0, false)).then(start(1))
    .then(disappear(1, false)).then(leave).expect(doubleLoss and idleMissing and mayStop and Safety)
  run rejectionTest = paused.then(reject(0)).expect(ready and not(missing) and not(mayClear))
    .then(acquire).then(submit).expect(slot(0).registered == 1 and active == 1 and Safety)
  run failureTest = init.then(submit).then(start(1)).then(finish(1, false)).then(reject(0))
    .expect(finalReports and not(mayClear) and Safety)
  run livePeerTest = paused.then(acquire.fail())
  run lateReceiptTest = paused.then(disappear(0, false)).then(cutoff(0).fail())
  run renewedTest = paused.then(renewMissingStep).expect(not(Safety))
  // The second task can still finish even after a peer lost its output guard.
  run siblingTest = init.then(submit).then(start(0)).then(disappear(0, false))
    .then(start(1)).then(finish(1, true)).expect(idleMissing and slot(1).issue == Clean and Safety)
}
