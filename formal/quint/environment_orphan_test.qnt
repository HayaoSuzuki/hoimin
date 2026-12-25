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

  // The abstract state s has already consumed the entire grant. The
  // concrete registry visits one worker at a time under the mutex.
  var walk: { cursor: int, slots: int -> Entry }
  def physical(i: int): Entry = walk.slots.get(i)
  def registerAt(x: Entry): Entry =
    if (x.issue == Deferred) { ...x, issue: Awaiting, active: true, registered: x.registered + 1 }
    else x
  val locked = walk.cursor < workers.size()
  val visibleActive = workers.filter(i => physical(i).active).size()
  val projected = workers.forall(i =>
    (if (i < walk.cursor) physical(i) else registerAt(physical(i))) == slot(i))
  val stable = workers.forall(i => physical(i) == slot(i))
  action visit = all {
    locked, s' = s,
    walk' = { cursor: walk.cursor + 1, slots: walk.slots.setBy(walk.cursor, registerAt) }
  }
  action updatePhysical(i: int, x: Entry): bool = all {
    physical(i).active, walk' = walk.with("slots", walk.slots.set(i, x))
  }
  action started(i: int): bool = all { start(i), updatePhysical(i, physical(i).with("starts", 1)) }
  action lost(i: int): bool = all {
    disappear(i, false), updatePhysical(i, physical(i).with("active", false))
  }
  action read(ignore: bool): bool = all { not(locked) or ignore, walk' = walk, s' = s }
  action stop = all { not(locked), leave, walk' = walk }
  action partial = all { init, walk' = { cursor: 0, slots: workers.mapBy(_ => fresh) } }
    .then(all { submit, walk' = walk })
    .then(visit).expect(visibleActive == 1 and active == 2 and projected)
  action zero = partial.then(started(0)).then(lost(0))
    .expect(visibleActive == 0 and s.lostOutput and active == 1 and projected and Safety)
  run guardGapTest = zero.then(visit).then(read(false))
    .expect(visibleActive == 1 and stable and projected and s.lostOutput and Safety)
  run earlyEntryTest = partial.then(lost(0)).expect(visibleActive == 0 and projected)
    .then(visit).then(lost(1)).then(stop)
    .expect(visibleActive == 0 and stable and doubleLoss and not(s.lostOutput) and Safety)
  run earlyLossTest = partial.then(lost(1).fail())
  run lockedDropTest = zero.then(stop.fail())
  run lockedSnapshotTest = zero.then(read(false).fail())
  run staleSnapshotTest = zero.then(read(true))
    .expect(physical(1).issue == Deferred and slot(1).issue == Awaiting and not(stable))
}
