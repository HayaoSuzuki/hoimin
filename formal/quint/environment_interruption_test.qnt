module environment_interruption_test {
  import environment_interruption.* from "./environment_interruption"
  import environment_contention as C from "./environment_contention"

  // Applying the ordinary coverage test to the raw slot would be wrong.
  run missingWriterTest = init.then(4.reps(_ => lostCreateStep))
    .expect(C::s.active == 0 and C::s.slot.get(0) == C::Creating and not(C::Safety) and Safety)
    .then(4.reps(_ => lostCreateStep)).expect(C::job(1).reply == C::Unavailable and Safety)
    .then(6.reps(_ => lostCreateStep)).expect(blocked and not(owed))
    .then(lostCreateStep).expect(owed and Safety)

  run detachedResetTest = init.then(10.reps(_ => lostResetStep))
    .expect(C::detached and not(interrupted) and C::s.active == 1)
    .then(lostResetStep).expect(staleReset and C::s.active == 0 and Safety)
    .then(8.reps(_ => lostResetStep)).expect(owed and C::job(2).reply == C::Unavailable and Safety)

  run peerTest = init.then(10.reps(_ => lostPeerStep))
    .expect(blocked and C::holders(0) == Set(0) and lost.get(1) and not(owed) and Safety)
    .then(9.reps(_ => lostPeerStep))
    .expect(owed and authorized(0, true, true) and authorized(1, true, true) and Safety)

  run evidenceTest = init.then(15.reps(_ => lostCreateStep))
    .expect(not(authorized(1, true, true)) and not(authorized(0, false, true))
      and not(authorized(0, true, false)) and authorized(0, true, true))
  run doubleLossTest = init.then(4.reps(_ => lostCreateStep)).then(interrupt(0).fail())
  run queuedTest = init.then(2.reps(_ => lostCreateStep)).then(interrupt(0).fail())
  run unallocatedTest = init.then(11.reps(_ => emptyQueueStep))
    .expect(C::s.active == 0 and not(interrupted) and C::job(0).reply == C::Unstarted
      and not(authorized(0, true, true)) and Safety)
  run permissionTest = init.then(9.reps(_ => dirtyQueueStep))
    .expect(C::s.slot.get(0) == C::Dirty and C::s.active == 0 and not(interrupted) and Safety)
    .then(4.reps(_ => dirtyQueueStep)).expect(C::s.slot.get(0) == C::Resetting and Safety)
    .then(6.reps(_ => dirtyQueueStep)).expect(authorized(0, true, true) and Safety)
  run reservedTest = init.then(3.reps(_ => lostCreateStep)).then(beforeClaim(0).fail())
  run staleWriterTest = init.then(4.reps(_ => lostCreateStep))
    .then(all { C::publish(0, true), lost' = lost }.fail())
  run twoLossesTest = init.then(6.reps(_ => lostPeerStep)).then(interrupt(3)).then(interrupt(0))
    .expect(C::accounted(2) and not(C::accounted(1)) and C::s.active == 0 and Safety)
  run erroneousResetTest = init.then(4.reps(_ => reuseOnLossStep)).expect(not(Safety))

  // Pause after the lifecycle load. There is no live OS child and
  // both confirmations hold. A fresh load can see another count.
  var quiet: bool
  action observeInit = all { init, quiet' = false }
  action keep = all { lost' = lost, quiet' = quiet }
  action take = all { C::seal, lost' = lost, quiet' = (C::s.active == 0) }
  action own = all { C::submit(0), keep }.then(all { C::poll(0), keep })
    .then(all { C::claim(0), keep })
  val sampled = C::s.sealed and quiet and C::s.slot.get(0) != C::Unused
  run ownerLostBetweenLoadsTest = observeInit.then(own).then(take).expect(C::toQuiet == 2)
    .then(all { interrupt(0), quiet' = quiet })
    .expect(not(sampled) and C::toQuiet == 0 and authorized(0, true, true) and Safety)
  run lateRegistrationTest = observeInit.then(own).then(all { C::publish(0, true), keep })
    .then(all { C::release(0), keep }).then(all { C::leave(0), keep }).then(take)
    // Negative control. This insertion violates the stopped-dispatch premise.
    .then(all { C::submit(1), keep })
    .expect(sampled and not(authorized(0, true, true)) and Safety)
    .then(all { C::poll(1), keep }).then(all { C::claim(1), keep })
    .expect(C::job(1).reply == C::Unavailable and C::s.slot.get(0) == C::Dirty and Safety)
}
