module environment_contention_test {
  import environment_contention.* from "./environment_contention"
  import environment_orphan as D from "./environment_orphan"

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

  run maximumTest = init.then((limit - 1).reps(_ => gapStep))
    .expect(not(complete) and Safety).then(gapStep).expect(complete and s.index == limit and Safety)
    .then(step.fail())
  run stutterTest = init.then(submit(0)).then(s' = { ...s, index: s.index + 1 })
    .expect(consistent(s.slot) and not(Safety))

  action own = submit(0).then(poll(0)).then(claim(0))
  action detachedOwner = own.then(leave(0)).expect(detached and s.active == 1 and Safety)
  // Mix an owner, a queued call, an unpolled request and a peer that
  // has already published. Six operations suffice to clear four guards.
  action mixed = own.then(submit(1)).then(poll(1)).then(submit(2))
    .then(submit(3)).then(poll(3)).then(claim(3)).then(publish(3, true)).then(seal)
  run quietTest = init.then(mixed).expect(toQuiet == 6 and s.active == 4 and Safety)
    .then(leave(2)).then(claim(1)).expect(toQuiet == 4 and job(1).reply == Unavailable)
    .then(publish(0, false)).then(release(0)).then(release(1))
    .expect(toQuiet == 1 and s.active == 1 and Safety)
    .then(release(3)).expect(toQuiet == 0 and s.active == 0 and not(settled) and Safety)
    .then(leave(3)).then(leave(1)).then(leave(0)).expect(settled and done)
  run delayedPollTest = init.then(submit(0)).then(seal).expect(toQuiet == 1)
    .then(poll(0)).expect(toQuiet == 2).then(claim(0)).then(release(0))
    .expect(toQuiet == 0 and job(0).waiting and Safety)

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

  // A ticket also stands for its distinct effect, run, root and limits.
  // The first claimant supplies the handle and destroy request. Record
  // the current hook separately so stale resets cannot pass by accident.
  type Hook = { handle: int, source: int }
  pure val absent = { handle: -1, source: -1 }
  var saved: int -> Hook
  var hook: Hook
  action bindingInit = all { init, saved' = workers.mapBy(_ => absent), hook' = absent }
  action keep = all { saved' = saved, hook' = hook }
  action prepare(i: int, overwrite: bool): bool = all {
    claim(i),
    val w = worker(i)
    val slot = s.slot.get(w)
    val owner = if (slot == Unused) i else saved.get(w).handle
    val current = { handle: owner, source: i }
    if (s.sealed or not(Set(Unused, Dirty).contains(slot))) all { saved' = saved, hook' = absent }
    else all {
      saved' = if (slot == Unused or overwrite) saved.set(w, current) else saved,
      hook' = current
    }
  }
  action register(i: int): bool = all { submit(i), keep }
  action start(i: int): bool = all { poll(i), keep }
  action finish(i: int): bool = all { publish(i, true), keep }
    .then(all { release(i), keep }).then(all { leave(i), keep })
  action secondWins = register(0).then(register(1)).then(register(2)).then(start(1))
    .then(prepare(1, false)).expect(hook == { handle: 1, source: 1 } and Safety)
    .then(finish(1)).then(start(0))
  val original = saved.get(0) == { handle: 1, source: 1 }
  run bindingTest = bindingInit.then(secondWins).then(prepare(0, false))
    .expect(original and hook == { handle: 1, source: 0 } and Safety)
    .then(finish(0)).then(start(2)).then(prepare(2, false))
    .expect(original and hook == { handle: 1, source: 2 } and Safety)
    .then(finish(2)).then(all { seal, keep }).expect(original and done)
  run overwriteTest = bindingInit.then(secondWins).then(prepare(0, true))
    .expect(not(original) and hook == { handle: 1, source: 0 } and Safety)
  run refusalTest = bindingInit.then(secondWins).then(prepare(0, false))
    .then(start(2)).then(prepare(2, false))
    .expect(original and job(2).reply == Unavailable and hook == absent and Safety)
    .then(register(3)).then(start(3)).then(prepare(3, false))
    .expect(overlap and original and saved.get(1) == { handle: 3, source: 3 } and Safety)
  run sealedBindingTest = bindingInit.then(register(0)).then(start(0)).then(all { seal, keep })
    .then(prepare(0, false)).expect(hook == absent and saved.get(0) == absent and Safety)

  // The lower external worker key belongs to the independent peer.
  // Use the first issuing ticket as a stable label across retries.
  pure def externalKey(w: int): int = if (w == 0) 4294967295 else 7
  pure val byKey = [1, 0]
  val allocated = workers.filter(w => s.slot.get(w) != Unused)
  def exactOrder(order: List[int]): bool = if (order.length() != D::workers.size()) false else all {
    D::workers.map(i => order.nth(i)) == allocated,
    externalKey(order.nth(0)) < externalKey(order.nth(1)),
    allocated.forall(w => saved.get(w).handle == saved.get(w).source)
  }
  def rows(order: List[int]): List[(int, D::Issue)] =
    [0, 1].foldl([], (out, i) => if (D::slot(i).issue == D::Clean) out
      else out.append((saved.get(order.nth(i)).source, D::slot(i).issue)))
  action handoff(order: List[int]): bool = all {
    Safety, s.sealed, s.active == 0, exactOrder(order), keep, D::init
  }
  action unpolledPeer(overwrite: bool): bool = bindingInit.then(secondWins).then(prepare(0, overwrite))
    .then(finish(0)).then(register(3)).then(start(3)).then(prepare(3, false))
    .then(all { publish(3, true), keep }).then(all { release(3), keep }).then(all { seal, keep })
  action twoKeys(overwrite: bool): bool = unpolledPeer(overwrite).then(all { leave(2), keep })
  run unpolledTransferTest = unpolledPeer(false).expect(exactOrder(byKey) and s.active == 1)
    .then(handoff(byKey).fail())
  action transferred = twoKeys(false).expect(job(3).waiting and job(3).phase == Finished and s.active == 0)
    .then(handoff(byKey)).then(all { keep, D::submit })
    .then(all { keep, D::disappear(0, false) }).then(all { keep, D::cutoff(1) })
  run keyOrderTest = transferred.expect(D::Safety and rows(byKey) == [(3, D::Awaiting), (1, D::Deferred)])
    .expect(rows([0, 1]) != rows(byKey) and D::ready)
  run retryKeyTest = transferred.then(all { keep, D::leave }).then(all { keep, D::acquire })
    .then(all { keep, D::submit }).then(all { keep, D::start(1) })
    .then(all { keep, D::finish(1, true) })
    .expect(D::Safety and rows(byKey) == [(3, D::Awaiting)] and D::idleMissing)
  run clippedTest = twoKeys(false)
    .expect(allocated.filter(w => externalKey(w) < tickets.size()) == Set() and allocated.size() == 2)
  run insertionOrderTest = twoKeys(false).then(handoff([0, 1]).fail())
  run missingKeyTest = twoKeys(false).then(handoff([1]).fail())
  run duplicateKeyTest = twoKeys(false).then(handoff([1, 1]).fail())
  run overwrittenCleanupTest = twoKeys(true).then(handoff(byKey).fail())
}
