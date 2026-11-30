// Starts after an execution output and its observation have been committed.
module ReduceTrialSpoolRemoval {
  type Worker = Idle | Queued | Unlinking | Removed | Failed | Skipped | Joined
  type Outcome = Waiting | Success | IoFailure | Deadline | Interrupted | DiskStopped
    | AbandonedBeforeUnlink | AbandonedAfterUnlink
  type State = {
    worker: Worker, outcome: Outcome, now: int, signal: bool, disk: bool,
    recorded: bool, spool: bool, report: bool, reclaimed: bool,
  }

  var s: State
  pure val cutoff = 10

  action init = s' = {
    worker: Idle, outcome: Waiting, now: 0, signal: false, disk: false,
    recorded: true, spool: true, report: false, reclaimed: false,
  }

  action queue = all {
    s.worker == Idle,
    s' = { ...s, worker: Queued },
  }

  action startWithPolicy(at: int, ignoresDrop: bool): bool = all {
    s.worker == Queued,
    s.outcome == Waiting or (ignoresDrop and s.outcome == AbandonedBeforeUnlink),
    s.now <= at,
    at < cutoff,
    s' = { ...s, worker: Unlinking, now: at },
  }

  action start(at: int): bool = startWithPolicy(at, false)

  action abandon = all {
    s.worker != Idle,
    s.outcome == Waiting,
    s' = { ...s,
      outcome: if (s.worker == Queued) AbandonedBeforeUnlink else AbandonedAfterUnlink },
  }

  action finish(removed: bool): bool = all {
    s.worker == Unlinking,
    s' = { ...s, worker: if (removed) Removed else Failed, spool: not(removed) },
  }

  pure def decide(worker: Worker, at: int, signal: bool, disk: bool): Outcome =
    if (at >= cutoff) Deadline
    else if (signal) Interrupted
    else if (disk) DiskStopped
    else if (worker == Removed) Success
    else if (worker == Failed) IoFailure
    else Waiting

  action observe(at: int, signal: bool, disk: bool, waitForUnlink: bool, loseObservation: bool): bool = all {
    s.outcome == Waiting,
    s.worker != Idle,
    s.now <= at,
    val outcome = if (waitForUnlink and s.worker == Unlinking) Waiting else decide(s.worker, at, signal, disk)
    s' = { ...s, now: at, signal: signal, disk: disk, outcome: outcome,
      recorded: s.recorded and not(loseObservation and outcome != Waiting) },
  }

  action skip = all {
    s.worker == Queued,
    s.outcome != Waiting,
    s' = { ...s, worker: Skipped },
  }

  action join = all {
    s.outcome != Waiting,
    s.worker.in(Set(Removed, Failed, Skipped)),
    s' = { ...s, worker: Joined },
  }

  action settle(allowUnjoined: bool): bool = all {
    s.outcome != Waiting,
    allowUnjoined or s.worker == Joined,
    not(s.reclaimed),
    s' = { ...s, report: true, reclaimed: true, spool: false },
  }

  action step = any {
    queue, start(2), start(3), finish(true), finish(false), skip, join, settle(false), abandon,
    observe(3, false, false, false, false), observe(3, true, true, false, false),
    observe(3, false, true, false, false), observe(10, true, true, false, false),
    observe(10, false, false, false, false),
  }

  action held(at: int, signal: bool, disk: bool, waitForUnlink: bool,
      loseObservation: bool, allowUnjoined: bool): bool =
    match s.worker {
      | Idle => queue
      | Queued => start(2)
      | Unlinking => if (s.outcome == Waiting) observe(at, signal, disk, waitForUnlink, loseObservation)
        else if (allowUnjoined) settle(true) else finish(true)
      | Joined => if (s.reclaimed) s' = s else settle(false)
      | _ => join
    }

  action heldDeadlineStep = held(10, false, false, false, false, false)
  action heldInterruptStep = held(3, true, false, false, false, false)
  action heldDiskStep = held(3, false, true, false, false, false)
  action waitsForUnlinkStep = held(10, false, false, true, false, false)
  action losesObservationStep = held(3, true, false, false, true, false)
  action reclaimsWhileHeldStep = held(10, false, false, false, false, true)

  action queuedDeadlineStep = match s.worker {
    | Idle => queue
    | Queued => if (s.outcome == Waiting) observe(10, false, false, false, false) else skip
    | Skipped => join
    | Joined => if (s.reclaimed) s' = s else settle(false)
    | _ => s' = s
  }

  action dropped(afterAdmission: bool, ignoresDrop: bool): bool = match s.worker {
    | Idle => queue
    | Queued =>
      if (s.outcome == Waiting) {
        if (afterAdmission) start(2) else abandon
      } else if (ignoresDrop) startWithPolicy(2, true) else skip
    | Unlinking => if (s.outcome == Waiting) abandon else finish(true)
    | Joined => if (s.reclaimed) s' = s else settle(false)
    | _ => join
  }

  action droppedQueuedStep = dropped(false, false)
  action droppedUnlinkingStep = dropped(true, false)
  action unlinksAfterDropStep = dropped(false, true)

  action resultBeforeDeadline(removed: bool): bool =
    if (s.worker == Idle) queue
    else if (s.worker == Queued) start(2)
    else if (s.worker == Unlinking) finish(removed)
    else if (s.outcome == Waiting) observe(3, false, false, false, false)
    else if (s.worker != Joined) join
    else if (not(s.reclaimed)) settle(false)
    else s' = s

  action removedStep = resultBeforeDeadline(true)
  action failedStep = resultBeforeDeadline(false)

  val Safety = all {
    s.now >= cutoff implies s.outcome == Deadline,
    s.now < cutoff and s.signal implies s.outcome == Interrupted,
    s.now < cutoff and not(s.signal) and s.disk implies s.outcome == DiskStopped,
    s.recorded,
    s.outcome == AbandonedBeforeUnlink and not(s.reclaimed)
      implies (s.spool and s.worker != Unlinking),
    s.report implies s.worker == Joined,
    s.reclaimed implies (s.worker == Joined and not(s.spool)),
  }
}
