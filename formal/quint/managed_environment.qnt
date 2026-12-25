// Each allocated handle names a distinct cell (see database_isolation).
// A hook's observable success certifies the seed. The process gate checks
// cancellation again between hook completion and the actual test spawn.
module managed_environment {
  type Phase = Baseline | Testing | Stopping | Drained
  type Slot = Unused | Creating | Resetting | Ready | Running | Dirty
            | Expired | MemoryLimited | ProcessLimited | Quarantined | Destroying | Done | Leaked
  type State = { phase: Phase, slot: int -> Slot, seeded: int -> bool,
    creates: int -> int, destroys: int -> int, errors: int, kills: int,
    nonzero: int, unscored: int, late: int, stale: bool, passed: bool }
  pure val workers = Set(0, 1)
  var s: State

  pure val initial = {phase: Baseline, slot: workers.mapBy(_ => Unused),
    seeded: workers.mapBy(_ => false), creates: workers.mapBy(_ => 0),
    destroys: workers.mapBy(_ => 0), errors: 0, kills: 0,
    nonzero: 0, unscored: 0, late: 0, stale: false, passed: false}
  action init = s' = initial

  pure def busy(t: Slot): bool = Set(Creating, Resetting, Ready, Running).contains(t)
  val quiet = workers.forall(w => not(busy(s.slot.get(w))))
  def openFor(w: int): bool = s.phase == Testing or (s.phase == Baseline and w == 0)
  def at(w: int, t: Slot): State = s.with("slot", s.slot.set(w, t))
  pure def needsReset(t: Slot): bool = Set(Dirty, Expired, MemoryLimited, ProcessLimited).contains(t)
  pure def owed(t: Slot): bool = t == Quarantined or needsReset(t)

  action reserve(w: int): bool = all {
    openFor(w),
    val t = s.slot.get(w)
    all {
      t == Unused or needsReset(t),
      s' = if (t == Unused) at(w, Creating).with("creates", s.creates.set(w, s.creates.get(w)+1))
           else at(w, Resetting)
    }
  }
  action prepared(w: int, ok: bool, skip: bool): bool = all {
    openFor(w) or (s.phase == Stopping and not(ok)),
    Set(Creating, Resetting).contains(s.slot.get(w)),
    s' = if (ok) at(w, Ready).with("seeded", s.seeded.set(w, not(skip)))
         else at(w, Quarantined).with("errors", s.errors+1).with("phase", Stopping)
  }
  action launch(w: int): bool = all {
    openFor(w), s.slot.get(w) == Ready,
    s' = at(w, Running).with("stale", s.stale or not(s.seeded.get(w)))
      .with("seeded", s.seeded.set(w, false))
  }
  type Result = Pass | Fail | Timeout | HitMemoryLimit | HitProcessLimit
  pure def returned(result: Result): Slot =
    match result {
      | Timeout => Expired
      | HitMemoryLimit => MemoryLimited
      | HitProcessLimit => ProcessLimited
      | _ => Dirty
    }
  action finish(w: int, result: Result): bool = all {
    openFor(w) or s.phase == Stopping, s.slot.get(w) == Running,
    val hit = s.phase == Testing and result == Fail
    s' = at(w, returned(result))
      .with("passed", s.passed or (s.phase == Baseline and result == Pass))
      .with("phase", if (s.phase == Stopping or (s.phase == Baseline and result != Pass)) Stopping else Testing)
      .with("kills", if (hit) s.kills+1 else s.kills)
      .with("late", if (s.phase == Stopping) s.late+1 else s.late)
      .with("nonzero", if (result == Fail) s.nonzero+1 else s.nonzero)
      .with("unscored", if (result == Fail and (not(s.passed) or s.phase == Stopping)) s.unscored+1 else s.unscored)
  }
  action stop = all {
    s.phase == Testing or s.phase == Baseline, s' = s.with("phase", Stopping)
  }
  action reap(w: int): bool = all {
    s.phase == Stopping, busy(s.slot.get(w)), s' = at(w, Quarantined)
  }
  action drain = all { s.phase == Stopping, quiet, s' = s.with("phase", Drained) }
  pure def canDestroy(p: State, w: int): bool =
    p.phase == Drained and owed(p.slot.get(w))
  pure def destroying(p: State, w: int): State =
    p.with("slot", p.slot.set(w, Destroying)).with("destroys", p.destroys.set(w, p.destroys.get(w)+1))
  pure def receipt(p: State, w: int, ok: bool): State =
    if (ok) p.with("slot", p.slot.set(w, Done))
    else p.with("slot", p.slot.set(w, Leaked)).with("errors", p.errors+1)
  action destroy(w: int): bool = all {
    canDestroy(s, w), s' = destroying(s, w)
  }
  action disposed(w: int, ok: bool): bool = all {
    s.slot.get(w) == Destroying, s' = receipt(s, w, ok)
  }

  // -1 denotes the original project. Worker identity survives a cwd change.
  pure def view(w: int, hook: bool, mutant: bool, useCwd: bool): { cwd: int, root: int, mutant: bool } = {
    val cwd = if (hook) -1 else w
    { cwd: cwd, root: if (useCwd) cwd else w, mutant: not(hook) and mutant }
  }
  pure def validView(w: int, useCwd: bool): bool = {
    val hook = view(w, true, true, useCwd)
    val test = view(w, false, true, useCwd)
    all { hook.cwd == -1, hook.root == w, not(hook.mutant),
      test.cwd == w, test.root == hook.root, test.mutant,
      not(view(w, false, false, useCwd).mutant) }
  }
  val started = s.slot.get(0) == Running
  val overlap = workers.forall(w => s.slot.get(w) == Running)
  val interrupted = workers.exists(w => s.slot.get(w) == Expired)
  val quarantined = workers.exists(w => s.slot.get(w) == Quarantined)
  val cancelling = s.phase == Stopping and not(quiet)
  val partial = s.errors > 0 and s.slot.get(0) == Quarantined
  val released = workers.exists(w => s.slot.get(w) == Done)
  val leaked = workers.exists(w => s.slot.get(w) == Leaked)
  val detected = s.kills > 0
  val baselineFailure = not(s.passed) and s.late == 0 and s.phase == Stopping and s.slot.get(0) == Dirty
  val baselineTimeout = not(s.passed) and s.late == 0 and s.phase == Stopping and s.slot.get(0) == Expired
  val memoryLimited = workers.exists(w => s.slot.get(w) == MemoryLimited)
  val processLimited = workers.exists(w => s.slot.get(w) == ProcessLimited)
  val lateExit = s.late > 0
  val peerErrors = s.phase == Stopping and s.errors == 2
  // A failed preparation still owes a destroy. Count reservations from
  // the hook ledger independently of the slots that gate global drain.
  val active = workers.filter(w => busy(s.slot.get(w))).size()
  val waiting = workers.filter(w => owed(s.slot.get(w))).size()
  val outstanding = workers.fold(0, (n, w) => n + s.creates.get(w) - s.destroys.get(w))
  val peerBlocked = s.phase == Stopping and active > 0 and waiting > 0
  val failureWithPeer = peerBlocked and s.errors > 0
  // Unused capacity never acquired a handle. A destroy in flight
  // consumes the last outstanding command before its receipt arrives.
  val settled = s.phase == Drained and
    workers.forall(w => Set(Unused, Done, Leaked).contains(s.slot.get(w)))
  val clean = settled and not(leaked)
  val partlyUsed = settled and workers.exists(w => s.creates.get(w) == 0) and
    workers.exists(w => s.creates.get(w) == 1)
  val Safety = all {
    settled iff (s.phase == Drained and outstanding == 0 and
      workers.forall(w => s.slot.get(w) != Destroying)),
    clean iff (s.phase == Drained and workers.forall(w => Set(Unused, Done).contains(s.slot.get(w)))),
    not(s.stale), s.kills + s.unscored == s.nonzero,
    lateExit implies Set(Stopping, Drained).contains(s.phase),
    s.late + active <= workers.size(),
    outstanding == active + waiting,
    s.phase == Baseline implies not(s.passed),
    s.phase == Testing implies s.passed,
    not(s.passed) implies (s.slot.get(1) == Unused and s.kills == 0),
    (s.errors > 0 or quarantined) implies Set(Stopping, Drained).contains(s.phase),
    s.phase == Drained implies quiet,
    leaked implies s.errors > 0,
    workers.forall(w => all {
      s.creates.get(w) == (if (s.slot.get(w) == Unused) 0 else 1),
      s.destroys.get(w) >= 0 and s.destroys.get(w) <= s.creates.get(w),
      s.destroys.get(w) > 0 implies s.phase == Drained,
      canDestroy(s, w) iff (s.phase == Drained and s.destroys.get(w) < s.creates.get(w)),
      s.slot.get(w) == Ready implies s.seeded.get(w),
      Set(Destroying, Done, Leaked).contains(s.slot.get(w)) iff s.destroys.get(w) == 1
    })
  }
  action baselineStep =
    if (s.slot.get(0) == Creating) prepared(0, true, false)
    else if (s.slot.get(0) == Ready) launch(0)
    else if (started) finish(0, Pass)
    else reserve(0)

  action skipBaselineResetStep =
    if (s.phase == Baseline) baselineStep
    else if (s.slot.get(0) == Resetting) prepared(0, true, true)
    else reserve(0)

  // A failed baseline goes directly to finalization. Its handle is
  // still allocated even though no mutant has been admitted.
  action stopBaseline(result: Result): bool =
    if (started) finish(0, result)
    else if (s.phase == Baseline) baselineStep
    else if (s.phase == Stopping) drain
    else if (canDestroy(s, 0)) destroy(0)
    else disposed(0, true)
  action baselineFailureStep = stopBaseline(Fail)
  action baselineTimeoutStep = stopBaseline(Timeout)
  action baselineMemoryStep = stopBaseline(HitMemoryLimit)
  action baselineProcessStep = stopBaseline(HitProcessLimit)

  // Fail reset while the peer is running or has reserved its own reset.
  // Both handles remain owed until the last reservation settles.
  action peerStep(resetPeer: bool): bool =
    if (s.phase == Baseline) baselineStep
    else if (s.phase == Testing) {
      if (s.slot.get(1) == Unused) reserve(1)
      else if (s.slot.get(1) == Creating) prepared(1, true, false)
      else if (s.slot.get(1) == Ready) launch(1)
      else if (resetPeer and s.slot.get(1) == Running) finish(1, Pass)
      else if (resetPeer and s.slot.get(1) == Dirty) reserve(1)
      else if (s.slot.get(0) == Dirty) reserve(0)
      else prepared(0, false, false)
    }
    else if (s.phase == Stopping) {
      if (quiet) drain else if (resetPeer) prepared(1, false, false) else reap(1)
    }
    else if (s.slot.get(0) == Quarantined) destroy(0)
    else if (s.slot.get(1) == Quarantined) destroy(1)
    else if (s.slot.get(1) == Destroying) disposed(1, false)
    else disposed(0, true)
  action peerFailureStep = peerStep(false)
  action peerResetStep = peerStep(true)

  action lateExitStep =
    if (s.phase != Stopping and s.phase != Drained) peerFailureStep
    else if (s.slot.get(1) == Running) finish(1, Fail)
    else if (s.slot.get(1) == Dirty) {
      if (s.phase == Stopping) drain else destroy(1)
    }
    else peerFailureStep

  action advance(w: int): bool = any {
    reserve(w), prepared(w, true, false), prepared(w, false, false), prepared(w, true, false), launch(w),
    finish(w, Pass), finish(w, Fail), finish(w, Timeout), finish(w, HitMemoryLimit), finish(w, HitProcessLimit),
    reap(w), destroy(w), disposed(w, true), disposed(w, false)
  }
  action step = any { advance(0), advance(1), advance(0), advance(1), advance(0), advance(1), stop, drain }
}
