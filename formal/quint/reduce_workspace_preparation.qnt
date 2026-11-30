module ReduceWorkspacePreparationModel {
  const INLINE_ABANDONED_ROLLBACK: bool

  type Owner = NotStarted | Building | StartingMonitor | Ready | RolledBack | Transferred
  type Waiter = Waiting | Stopping | Stopped | Accepted | Abandoned | AbandonedQueued
  type Root = Absent | Present | Recoverable
  type Cause = NoStop | Deadline | Interrupted | Dropped
  type RollbackThread = NoRollback | BlockingWorker | FormerWaiter
  type Setup = { owner: Owner, waiter: Waiter, root: Root, now: int,
    deadline: int, grace: int, stopAt: int, cutoff: int, cause: Cause, cleanupReady: bool,
    rollbackThread: RollbackThread }

  val interruptAt = 3

  var s: Setup

  action init = s' = { owner: NotStarted, waiter: Waiting, root: Absent,
    now: 0, deadline: 10, grace: 2, stopAt: 10, cutoff: 12, cause: NoStop, cleanupReady: false,
    rollbackThread: NoRollback }

  action start = all {
    s.owner == NotStarted and s.waiter == Waiting,
    s' = { ...s, owner: Building, root: Present },
  }

  action complete = all {
    s.owner == StartingMonitor or (s.owner == Building and s.waiter != Waiting),
    s' = { ...s, owner: Ready },
  }

  action startMonitor = all {
    s.owner == Building and s.waiter == Waiting,
    s' = { ...s, owner: StartingMonitor },
  }

  action adopt = all {
    s.owner == Ready and s.waiter == Waiting and s.now < s.deadline,
    s' = { ...s, owner: Transferred, waiter: Accepted },
  }

  action expire(markEarly: bool): bool = all {
    s.waiter == Waiting,
    s' = { ...s, waiter: if (s.owner == RolledBack) Stopped else Stopping,
      now: if (s.now < s.deadline) s.deadline else s.now, cause: Deadline,
      cleanupReady: s.cleanupReady or (markEarly and s.root == Present) },
  }

  action interrupt(at: int): bool = all {
    s.waiter == Waiting and s.now <= at and at < s.deadline,
    s' = { ...s, waiter: Stopping, now: at, stopAt: at, cutoff: at + s.grace, cause: Interrupted },
  }

  action abandon(at: int): bool = all {
    s.waiter.in(Set(Waiting, Stopping)) and s.now <= at,
    s' = { ...s, now: at,
      waiter: if (s.owner == NotStarted) AbandonedQueued else Abandoned,
      cause: if (s.waiter == Stopping) s.cause else if (at < s.deadline) Dropped else Deadline,
      stopAt: if (s.waiter == Stopping or at >= s.deadline) s.stopAt else at,
      cutoff: if (s.waiter == Stopping or at >= s.deadline) s.cutoff else at + s.grace },
  }

  action exhaust = all {
    s.waiter == Stopping,
    s' = { ...s, waiter: Stopped, now: s.cutoff },
  }

  action reachAbandonedCutoff = all {
    s.waiter == Abandoned and s.owner != RolledBack and s.now < s.cutoff,
    s' = { ...s, now: s.cutoff },
  }

  action reachReceiptDeadline = all {
    s.owner == Ready and s.waiter == Waiting and s.now < s.deadline,
    s' = { ...s, now: s.deadline },
  }

  action reachParkedCutoff = all {
    s.owner == Ready and s.waiter == Waiting and s.now == s.deadline and s.now < s.cutoff,
    s' = { ...s, now: s.cutoff },
  }

  action abandonExpiredReceipt = all {
    s.waiter == Waiting and s.now >= s.deadline,
    abandon(s.now),
  }

  action rollback(blocking: bool): bool = all {
    s.owner == Ready and (s.waiter.in(Set(Stopping, Stopped, Abandoned)) or
      (s.waiter == Waiting and s.now >= s.deadline)),
    s' = { ...s, owner: RolledBack, cleanupReady: true,
      waiter: if (s.waiter.in(Set(Waiting, Abandoned))) s.waiter else Stopped,
      rollbackThread: if (blocking) BlockingWorker else FormerWaiter,
      root: if (s.now >= s.cutoff) Recoverable else Absent },
  }

  action step = any { start, startMonitor, complete, adopt, expire(false), interrupt(interruptAt),
    abandon(3), abandon(6), abandon(10), abandonExpiredReceipt, exhaust, reachAbandonedCutoff,
    reachReceiptDeadline, reachParkedCutoff,
    rollback(not(INLINE_ABANDONED_ROLLBACK and s.waiter == Abandoned)) }

  action acceptStep = match s.owner {
    | NotStarted => start
    | Building => startMonitor
    | StartingMonitor => complete
    | _ => adopt
  }

  action stopDuringSetup(interrupted: bool, waitOutGrace: bool, holdMonitor: bool): bool =
    if (s.owner == NotStarted) start
    else if (s.owner == Building and s.waiter == Waiting and holdMonitor) startMonitor
    else if (s.waiter == Waiting) (if (interrupted) interrupt(interruptAt) else expire(false))
    else if (s.waiter == Stopping and waitOutGrace) exhaust
    else if (s.owner.in(Set(Building, StartingMonitor))) complete
    else rollback(true)

  action graceStep = stopDuringSetup(false, false, false)
  action retainedStep = stopDuringSetup(false, true, false)
  action interruptGraceStep = stopDuringSetup(true, false, false)
  action interruptRetainedStep = stopDuringSetup(true, true, false)
  action monitorGraceStep = stopDuringSetup(false, false, true)
  action monitorRetainedStep = stopDuringSetup(false, true, true)
  action monitorInterruptedStep = stopDuringSetup(true, true, true)
  action interruptBeforeSetupStep = if (s.waiter == Waiting) interrupt(interruptAt) else exhaust

  action droppedQueuedStep = if (s.waiter == Waiting) abandon(3) else s' = s

  action dropReady(blocking: bool, late: bool): bool = match s.owner {
    | NotStarted => start
    | Building => startMonitor
    | StartingMonitor => complete
    | Ready => if (s.waiter == Waiting) abandon(3)
               else if (late and s.now < s.cutoff) reachAbandonedCutoff
               else rollback(blocking)
    | _ => s' = s
  }

  action droppedReadyStep = dropReady(true, false)
  action droppedReadyLateStep = dropReady(true, true)
  action dropsReadyOnWaiterStep = dropReady(false, false)

  action parkedDeadlineStep = match s.owner {
    | Ready => if (s.now < s.deadline) reachReceiptDeadline else rollback(true)
    | RolledBack => if (s.waiter == Waiting) expire(false) else s' = s
    | _ => acceptStep
  }

  action startsAbandonedPreparationStep =
    if (s.waiter == Waiting) abandon(3) else
    s' = { ...s, owner: Building, root: Present }

  action prematureReadyStep = if (s.owner == NotStarted) start else expire(true)
  action lateMonitorHandoffStep = match s.owner {
    | NotStarted => start
    | Building => startMonitor
    | StartingMonitor =>
      s' = { ...s, now: s.deadline, owner: Transferred, waiter: Accepted }
    | _ => adopt
  }

  val Safety = all {
    s.cleanupReady implies (s.owner == RolledBack),
    s.rollbackThread != FormerWaiter,
    (s.rollbackThread == BlockingWorker) == s.cleanupReady,
    (s.waiter == AbandonedQueued) implies (s.owner == NotStarted and s.root == Absent),
    s.cutoff == s.stopAt + s.grace,
    (s.cause == Dropped) implies (s.stopAt < s.deadline),
    (s.waiter == Accepted) == (s.owner == Transferred),
    (s.waiter == Accepted) implies (s.now < s.deadline and s.root == Present),
    (s.waiter == Accepted) implies (s.cause == NoStop),
    (s.cause == Interrupted) implies (s.stopAt == interruptAt),
    (s.waiter == Waiting and s.owner == RolledBack) implies (s.now >= s.deadline),
    (s.root == Recoverable) implies (s.cleanupReady and s.now >= s.cutoff),
  }
}

module ReduceWorkspacePreparation {
  import ReduceWorkspacePreparationModel(INLINE_ABANDONED_ROLLBACK=false).*
}

module ReduceWorkspacePreparationInlineRollback {
  import ReduceWorkspacePreparationModel(INLINE_ABANDONED_ROLLBACK=true).*
}
