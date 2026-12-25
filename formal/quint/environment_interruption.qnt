// The owned task can disappear while holding a reservation. The guard
// is dropped on unwind, even if Pool::run never publishes its result.
module environment_interruption {
  import environment_contention as C from "./environment_contention"
  var lost: int -> bool
  action init = all { C::init, lost' = C::workers.mapBy(_ => false) }

  // The owned future may never reach the registry. Its waiter can
  // observe the same join failure, but there is no lost publication.
  action beforeClaim(i: int): bool = all {
    C::job(i).phase == C::Queued,
    C::update(i, { ...C::job(i), phase: C::Finished, reply: C::Unstarted },
      -1, C::s.slot.get(C::worker(i))),
    lost' = lost
  }

  action interrupt(i: int): bool = all {
    C::job(i).phase == C::Holding,
    val w = C::worker(i)
    all {
      C::update(i, { ...C::job(i), phase: C::Finished, reply: C::Retired }, -1, C::s.slot.get(w)),
      lost' = lost.set(w, true)
    }
  }

  def reserved(w: int): bool = Set(C::Creating, C::Resetting).contains(C::s.slot.get(w))
  val effective = C::workers.mapBy(w => if (lost.get(w)) C::Quarantined else C::s.slot.get(w))
  def authorized(w: int, reap: bool, output: bool): bool = all {
    C::s.sealed, C::s.active == 0, reap, output, C::s.slot.get(w) != C::Unused
  }
  val Safety = all {
    C::consistent(effective),
    // One interruption replaces both a publication and a release.
    C::accounted(C::workers.filter(w => lost.get(w)).size()),
    C::workers.forall(w => all {
      lost.get(w) iff (reserved(w) and C::holders(w).size() == 0),
      (effective.get(w) == C::Unused) iff (C::s.slot.get(w) == C::Unused),
      (effective.get(w) == C::Dirty) iff (C::s.slot.get(w) == C::Dirty),
      authorized(w, true, true) implies Set(C::Dirty, C::Quarantined).contains(effective.get(w))
    })
  }
  val unstarted = C::tickets.exists(i => C::job(i).reply == C::Unstarted)
  val interrupted = C::workers.exists(w => lost.get(w))
  val bothLost = C::workers.forall(w => lost.get(w))
  val settled = C::settled
  val staleReset = C::workers.exists(w => lost.get(w) and C::s.slot.get(w) == C::Resetting)
  val owed = C::workers.exists(w => lost.get(w) and authorized(w, true, true))
  val blocked = interrupted and C::s.sealed and C::s.active > 0
  // Also sample with interruption restricted to owners. Otherwise the
  // early fault can end most calls before even the initial seed.
  action ownerStep = any {
    all { C::step, lost' = lost },
    interrupt(0), interrupt(1), interrupt(2), interrupt(3)
  }
  action step = any {
    all { C::step, lost' = lost },
    interrupt(0), interrupt(1), interrupt(2), interrupt(3),
    beforeClaim(0), beforeClaim(1), beforeClaim(2), beforeClaim(3)
  }

  // Before reserve a lost task leaves no lease state behind.
  // Other requests continue normally.
  action inject(before: List[C::Op], i: int, after: List[C::Op]): bool =
    if (C::s.index == before.length()) {
      if (C::job(i).phase == C::Queued) beforeClaim(i) else interrupt(i)
    }
    else all { C::schedule(before.concat([C::Retire(i)]).concat(after)), lost' = lost }

  action emptyQueueStep = inject([C::Submit(0), C::Poll(0)], 0,
    [C::Leave(0), C::Submit(1), C::Leave(1), C::Submit(2), C::Leave(2),
     C::Submit(3), C::Seal, C::Leave(3)])
  action dirtyQueueStep = inject([
    C::Submit(0), C::Poll(0), C::Claim(0), C::Accept(0), C::Release(0), C::Leave(0),
    C::Submit(1), C::Poll(1)], 1,
    [C::Leave(1), C::Submit(2), C::Poll(2), C::Claim(2), C::Accept(2), C::Release(2), C::Leave(2),
     C::Submit(3), C::Seal, C::Leave(3)])
  action lostCreateStep = inject([C::Submit(0), C::Poll(0), C::Claim(0)], 0,
    [C::Leave(0), C::Submit(1), C::Poll(1), C::Claim(1), C::Release(1), C::Leave(1),
     C::Submit(2), C::Leave(2), C::Submit(3), C::Seal, C::Leave(3)])
  action lostResetStep = inject([
    C::Submit(0), C::Poll(0), C::Claim(0), C::Accept(0), C::Release(0), C::Leave(0),
    C::Submit(1), C::Poll(1), C::Claim(1), C::Leave(1)], 1,
    [C::Submit(2), C::Poll(2), C::Claim(2), C::Release(2), C::Leave(2),
     C::Submit(3), C::Seal, C::Leave(3)])
  action lostPeerStep = inject([
    C::Submit(0), C::Poll(0), C::Claim(0), C::Submit(3), C::Poll(3), C::Claim(3),
    C::Submit(1), C::Submit(2), C::Seal], 3,
    [C::Leave(3), C::Leave(2), C::Poll(1), C::Claim(1), C::Release(1), C::Leave(1),
     C::Accept(0), C::Release(0), C::Leave(0)])

  action reuseOnLossStep =
    if (C::s.index < 3) lostCreateStep
    else all {
      C::update(0, { ...C::job(0), phase: C::Finished, reply: C::Retired }, -1, C::Dirty),
      lost' = lost.set(0, true)
    }
}
