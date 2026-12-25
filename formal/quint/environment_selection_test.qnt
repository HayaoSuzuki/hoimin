module environment_selection_test {
  import environment_selection.* from "./environment_selection"
  import environment_contention as C from "./environment_contention"
  run restoredTest = init.then(planWithReads(Database, 0, [1,0]))
    .expect(stale and Safety and s.reserved == 0)
  run consistentTest = init.then(planWithReads(Queue, 1, [1,1])).then(verify(true))
    .expect(s.phase == Verified and s.reserved == 0 and Safety)
  run lastOnlyTest = init.expect([1,0].foldl(true, (ok, digest) => digest == 0)
    and not(consistent(0, [1,0])))
  run plainTest = init.then(plan(Plain)).then(change(Project)).then(verify(true))
    .then(reload).then(capture).then(preflight).then(publish).then(originals).expect(plain and Safety)
    .then(seal).then(reap).then(drain).then(dispose).expect(s.submitted == 0 and Safety)
  run unknownTest = init.then(plan(Missing)).expect(unknown and Safety)
  run projectTest = init.then(plan(Queue)).then(change(Project)).then(verify(true))
    .expect(stale and Safety)
  run hookTest = init.then(plan(Database)).then(change(Hook)).then(verify(true))
    .expect(stale and Safety)
  run seedTest = init.then(plan(Database)).then(change(Seed)).then(verify(true))
    .expect(stale and Safety)
  run omitTest = init.then(omitSeedStep).then(omitSeedStep).then(omitSeedStep)
    .expect(not(Safety))
  run reloadTest = init.then(plan(Database)).then(verify(true)).then(change(Project))
    .then(reload).expect(stale and Safety)
  run dependencyTest = init.then(plan(Database)).then(verify(true)).then(change(Hook))
    .then(reload).expect(s.phase == Loaded).then(change(Hook)).then(capture)
    .then(preflight).then(publish).then(originals).then(reserve).expect(s.reserved == 1 and Safety)
  run copyTest = init.then(plan(Database)).then(verify(true)).then(reload)
    .then(change(Seed)).then(capture).then(change(Seed)).then(preflight)
    .expect(staleCopy and Safety)
  run liveTest = init.then(plan(Database)).then(verify(true)).then(reload)
    .then(capture).then(change(Seed)).then(preflight).expect(stale and Safety)
  run plainDriftTest = init.then(plan(Plain)).then(verify(true)).then(reload)
    .then(change(Project)).then(change(Seed)).then(capture).then(change(Seed))
    .then(preflight).expect(s.phase == Validated).then(publish).expect(plainDrift and Safety)
  run publicationEditTest = init.then(plan(Queue)).then(verify(true)).then(reload)
    .then(capture).then(preflight).then(change(Project)).then(publish)
    .expect(stale and Safety)
  run lateEditTest = init.then(plan(Queue)).then(verify(true)).then(reload)
    .then(capture).then(preflight).then(publish).then(change(Project)).then(originals)
    .expect(stale and Safety)
  run restoredOriginalTest = init.then(plan(Plain)).then(verify(true)).then(reload)
    .then(capture).then(change(Seed)).then(preflight).then(change(Seed)).then(publish).then(originals)
    .expect(plain and Safety)
  run emptyTest = init.then(plan(Database)).then(verify(true)).then(reload)
    .then(capture).then(preflight).then(publish).then(cancelCopy).then(reap).then(drain).then(dispose)
    .expect(emptyClose and Safety)
  run cleanupTest = init.then(plan(Database)).then(verify(true)).then(reload)
    .then(capture).then(preflight).then(publish).then(originals).then(reserve).then(seal)
    .then(reap).expect(pending and Safety).then(drain).then(dispose).expect(released and Safety)
  run reverseTest = init.then(plan(Queue)).then(verify(true)).then(reload)
    .then(capture).then(preflight).then(publish).then(originals).then(reserve).then(seal)
    .then(drain).expect(pending and Safety).then(reap).then(dispose).expect(released and Safety)

  // Carry the actual admission snapshot through the contention history.
  // On a quiet, sealed registry, project allocation onto worker zero.
  type Role = Probe | EnvironmentHook | Baseline | Mutant
  var prepared: Selection
  var allocated: bool
  def routed(role: Role): bool = prepared.name != Plain and Set(Baseline, Mutant).contains(role)
  action keep = all { prepared' = prepared, allocated' = allocated }
  action attach(n: Name): bool = all { init, prepared' = initial, allocated' = false }
    .then(all { plan(n), keep }).then(all { verify(true), keep }).then(all { reload, keep })
    .then(all { capture, keep }).then(all { preflight, keep }).then(all { publish, keep })
    .then(all { originals, keep })
    .then(all { Safety, s.phase == Admitted, prepared' = s, allocated' = false, C::init })
  action bypass(role: Role): bool = all { not(routed(role)), keep, C::s' = C::s }
  action queue(i: int, role: Role): bool = all { routed(role), C::submit(i), keep }
    .then(all { C::poll(i), keep })
  action acquire(i: int): bool = all { C::claim(i), keep }
  action finish(i: int, ok: bool): bool = all { C::publish(i, ok), keep }
    .then(all { C::release(i), keep })
  action stop = all { C::seal, keep }
  action transfer(w: int): bool = all {
    C::Safety, C::s.sealed, C::s.active == 0,
    s' = prepared, prepared' = prepared, allocated' = (C::s.slot.get(w) != C::Unused)
  }
  action cleanup = all { if (allocated) reserve else s' = s, keep }
    .then(all { seal, keep }).then(all { reap, keep })
    .then(all { drain, keep }).then(all { dispose, keep })
  val aligned = Safety and (allocated iff released)

  run plainBypassTest = attach(Plain).then(bypass(Baseline)).then(bypass(Mutant))
    .then(stop).then(transfer(0)).then(cleanup).expect(s.submitted == 0 and aligned)
  run hookBypassTest = attach(Database).then(bypass(Probe)).then(queue(0, Baseline))
    .then(acquire(0)).then(bypass(EnvironmentHook)).then(finish(0, true))
    .then(queue(1, Mutant)).then(acquire(1)).expect(C::s.slot.get(0) == C::Resetting and C::Safety)
    .then(finish(1, false)).then(stop).then(transfer(0)).then(cleanup).expect(released and aligned)
  action peer = attach(Queue).then(queue(3, Mutant)).then(acquire(3)).then(stop)
  run projectedPeerTest = peer.expect(C::s.active == 1 and C::Safety)
    .then(finish(3, true)).then(transfer(0)).then(cleanup).expect(emptyClose and aligned)
  run projectedOwnerTest = peer.then(finish(3, true)).then(transfer(1)).then(cleanup)
    .expect(released and aligned)
  run activePeerTest = peer.then(transfer(0).fail())
  run sealBeforeClaimTest = attach(Database).then(queue(0, Baseline)).then(stop).then(acquire(0))
    .expect(C::job(0).reply == C::Unavailable and C::Safety)
    .then(all { C::release(0), keep }).then(transfer(0)).then(cleanup).expect(emptyClose and aligned)
  run chargePeerTest = peer.then(finish(3, true)).then(transfer(0))
    .then(all { reserve, keep }).then(all { seal, keep })
    .then(all { reap, keep }).then(all { drain, keep })
    .then(all { dispose, keep }).expect(Safety and not(aligned))
}
