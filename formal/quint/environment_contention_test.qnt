module environment_contention_test {
  import environment_contention.* from "./environment_contention"

  val done = s.active == 0 and s.sealed and tickets.forall(i => not(job(i).waiting)) and Safety

  run reverseTest = init.then(8.reps(_ => reverseStep)).expect(overlap and detached and Safety)
    .then(4.reps(_ => reverseStep)).expect(refused and overlap and s.active == 2)
    .then(5.reps(_ => reverseStep)).expect(s.slot.get(0) == Resetting and Safety)
    .then(7.reps(_ => reverseStep)).expect(done and s.slot.get(0) == Dirty and s.slot.get(1) == Quarantined)

  run unreadTest = init.then(8.reps(_ => unreadStep)).expect(unread and s.active == 1 and Safety)
    .then(6.reps(_ => unreadStep)).expect(job(2).reply == Unavailable and holders(0) == Set(1))
    .then(6.reps(_ => unreadStep)).expect(done and s.slot.get(0) == Quarantined)

  run retiredTest = init.then(4.reps(_ => retiredStep)).expect(detached and Safety)
    .then(7.reps(_ => retiredStep)).expect(job(1).reply == Unavailable and not(s.sealed))
    .then(8.reps(_ => retiredStep)).expect(done and job(3).reply == Unavailable and s.slot.get(1) == Unused)

  run guardTest = init.then(7.reps(_ => gapStep)).expect(lateRelease and s.active == 2 and Safety)
    .then(7.reps(_ => gapStep)).expect(lateRelease and detached and s.active == 2 and Safety)
    .then(11.reps(_ => gapStep)).expect(done and s.slot.get(0) == Quarantined and s.slot.get(1) == Dirty)

  action own = submit(0).then(poll(0)).then(claim(0))
  action detachedOwner = own.then(leave(0)).expect(detached and s.active == 1 and Safety)
  run detachedTest = init.then(detachedOwner).then(publish(0, true)).then(release(0))
    .expect(s.active == 0 and Safety).then(release(0).fail())
  run doubleDropTest = init.then(detachedOwner).then(leave(0).fail())
  run doublePublishTest = init.then(detachedOwner).then(publish(0, true)).then(publish(0, false).fail())
  run unpolledTest = init.then(submit(0)).then(leave(0))
    .expect(s.active == 0 and s.slot.get(0) == Unused and Safety).then(poll(0).fail())
  action lost = own.then(submit(1)).then(poll(1)).then(claim(1))
  run refusedPublicationTest = init.then(lost).then(publish(1, true).fail())
  run lostTest = init.then(lost).then(publish(0, true))
    .expect(job(1).reply == Unavailable and s.slot.get(0) == Dirty and Safety).then(claim(1).fail())
  run sealTest = init.then(submit(0)).then(poll(0)).then(seal).then(claim(0))
    .expect(job(0).reply == Unavailable and s.slot.get(0) == Unused and Safety)
  run doubleHolderTest = init.then(own).then(submit(1)).then(poll(1))
    .then(update(1, job(1).with("phase", Holding), 0, Creating)).expect(not(Safety))
  run staleReleaseTest = init.then(7.reps(_ => gapStep))
    .then(update(0, job(0).with("phase", Finished), -1, Dirty)).expect(not(Safety))
  run earlyReleaseTest = init.then(5.reps(_ => releaseOnDropStep)).expect(not(Safety))
}
