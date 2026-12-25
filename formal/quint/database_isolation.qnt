// One baseline on worker 0, then arbitrary assignments to either worker.
// A cell abstracts a private copied fixture or a fresh pre-seeded namespace.
module database_isolation {
  type Phase = Preparing | Baseline | Testing | Stopping | Cleaned | Leaked
  type Slot = Ready | Reading | Dirty | TimedOut | Retired
  pure val workers = Set(0, 1)
  pure val seed = -1
  var phase: Phase
  var slots: int -> Slot
  var cells: int -> int
  var contaminated: bool
  var failed: bool
  var kills: int

  action init = all {
    phase' = Preparing, slots' = workers.mapBy(_ => Ready),
    cells' = workers.mapBy(_ => seed), contaminated' = false,
    failed' = false, kills' = 0,
  }

  action provision(ok: bool): bool = all {
    phase == Preparing,
    phase' = if (ok) Baseline else Stopping,
    failed' = not(ok), slots' = slots, cells' = cells,
    contaminated' = contaminated, kills' = kills,
  }

  pure def allowed(p: Phase, w: int, slot: Slot): bool =
    slot == Ready and (p == Testing or (p == Baseline and w == 0))

  // The shared-cell variant overwrites the peer's row after it committed.
  action start(w: int, shared: bool): bool = all {
    allowed(phase, w, slots.get(w)),
    slots' = slots.set(w, Reading),
    cells' = if (shared) workers.mapBy(_ => w) else cells.set(w, w),
    contaminated' = (contaminated or cells.get(w) != seed),
    phase' = phase, failed' = failed, kills' = kills,
  }

  val started = slots.get(0) == Reading

  type Result = Pass | Detected | Expired
  action finish(w: int, result: Result): bool = all {
    slots.get(w) == Reading,
    phase == Baseline or phase == Testing,
    slots' = slots.set(w, if (result == Expired) TimedOut else Dirty),
    phase' = if (phase == Baseline and result != Pass) Stopping else phase,
    contaminated' = (contaminated or cells.get(w) != w),
    kills' = if (phase == Testing and result == Detected) kills + 1 else kills,
    cells' = cells, failed' = failed,
  }

  pure def needsReset(slot: Slot): bool = slot == Dirty or slot == TimedOut
  action restore(w: int, ok: bool, skip: bool): bool = all {
    phase == Testing or phase == Baseline,
    needsReset(slots.get(w)),
    slots' = slots.set(w, if (ok) Ready else Retired),
    cells' = if (ok and not(skip)) cells.set(w, seed) else cells,
    phase' = if (ok) Testing else Stopping,
    failed' = not(ok), contaminated' = contaminated, kills' = kills,
  }
  val overlap = workers.forall(w => slots.get(w) == Reading)
  val interrupted = workers.exists(w => slots.get(w) == TimedOut)
  val privateReads = workers.forall(w => slots.get(w) != Reading or cells.get(w) == w)
  val fresh = workers.forall(w => slots.get(w) != Ready or cells.get(w) == seed)

  // Cancellation closes admission immediately. Existing writers still need draining.
  action stop = all {
    phase == Testing or phase == Baseline,
    phase' = Stopping, slots' = slots, cells' = cells,
    failed' = failed, contaminated' = contaminated, kills' = kills,
  }
  action drain(w: int): bool = all {
    phase == Stopping, slots.get(w) == Reading,
    slots' = slots.set(w, Retired), phase' = phase, cells' = cells,
    failed' = failed, contaminated' = contaminated, kills' = kills,
  }
  val quiet = workers.forall(w => slots.get(w) != Reading)
  action dispose(ok: bool): bool = all {
    phase == Stopping, quiet,
    phase' = if (ok) Cleaned else Leaked,
    slots' = slots, cells' = cells, failed' = failed,
    contaminated' = contaminated, kills' = kills,
  }
  val released = phase == Cleaned or phase == Leaked
  val quarantined = failed and workers.exists(w => slots.get(w) == Retired)
  val cancelling = phase == Stopping and not(quiet)
  val detected = kills > 0
  val Safety = all {
    fresh, privateReads, not(contaminated),
    failed implies (phase == Stopping or released),
    released implies quiet,
    phase == Baseline implies (slots.get(1) == Ready and kills == 0),
  }

  action baselineStep(skip: bool): bool =
    if (phase == Preparing) provision(true)
    else if (slots.get(0) == Ready) start(0, false)
    else if (slots.get(0) == Reading) finish(0, Pass)
    else restore(0, true, skip)

  action skipBaselineResetStep = baselineStep(true)
  val beforeTests = phase == Preparing or phase == Baseline

  // Either return in reverse order or lose the first worker's reset
  // while the second still holds a committed row.
  action peerStep(loseReset: bool): bool =
    if (beforeTests) baselineStep(false)
    else if (phase == Testing) {
      if (slots.get(0) == Ready) start(0, false)
      else if (slots.get(1) == Ready) start(1, false)
      else if (not(loseReset) and slots.get(1) == Reading) finish(1, Detected)
      else if (slots.get(0) == Reading) finish(0, Pass)
      else if (loseReset) restore(0, false, false)
      else stop
    }
    else if (slots.get(1) == Reading) drain(1)
    else dispose(not(loseReset))
  action overlapStep = peerStep(false)
  action resetFailureStep = peerStep(true)

  // Keep the peer reading across restoration and reuse of the timed-out cell.
  action timeoutRetryStep =
    if (beforeTests) baselineStep(false)
    else if (phase == Testing) {
      if (detected) stop
      else if (slots.get(0) == Ready) start(0, false)
      else if (slots.get(0) == Reading) finish(0, if (overlap) Detected else Expired)
      else if (slots.get(1) == Ready) start(1, false)
      else restore(0, true, false)
    }
    else if (slots.get(1) == Reading) drain(1)
    else dispose(true)

  action provisioningFailureStep =
    if (phase == Preparing) provision(false) else dispose(true)
  action stopBaseline(result: Result): bool =
    if (started) finish(0, result)
    else if (beforeTests) baselineStep(false)
    else dispose(true)
  action failedBaselineStep = stopBaseline(Detected)
  action baselineTimeoutStep = stopBaseline(Expired)

  action step = any {
    provision(true), provision(false),
    start(0, false), start(1, false),
    finish(0, Pass), finish(1, Pass),
    // A failed or expired baseline stops the run without scoring.
    { nondet r = Set(Detected, Expired).oneOf()
      any { finish(0, r), finish(1, r) } },
    restore(0, true, false), restore(1, true, false),
    any { restore(0, false, false), restore(1, false, false) },
    stop, drain(0), drain(1), dispose(true), dispose(false),
  }
}
