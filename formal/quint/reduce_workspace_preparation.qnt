module ReduceWorkspacePreparation {
  type Owner = NotStarted | Building | StartingMonitor | Ready | RolledBack | Transferred
  type Waiter = Waiting | Stopping | Stopped | Accepted
  type Root = Absent | Present | Recoverable
  type Cause = NoStop | Deadline | Interrupted
  type Setup = { owner: Owner, waiter: Waiter, root: Root, now: int,
    deadline: int, grace: int, cutoff: int, cause: Cause, cleanupReady: bool }

  var s: Setup

  action init = s' = { owner: NotStarted, waiter: Waiting, root: Absent,
    now: 0, deadline: 10, grace: 2, cutoff: 12, cause: NoStop, cleanupReady: false }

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
    s' = { ...s, waiter: Stopping, now: s.deadline, cause: Deadline,
      cleanupReady: markEarly and s.root == Present },
  }

  action interrupt(at: int): bool = all {
    s.waiter == Waiting and s.now <= at and at < s.deadline,
    s' = { ...s, waiter: Stopping, now: at, cutoff: at + s.grace, cause: Interrupted },
  }

  action exhaust = all {
    s.waiter == Stopping,
    s' = { ...s, waiter: Stopped, now: s.cutoff },
  }

  action rollback = all {
    s.owner == Ready and Set(Stopping, Stopped).contains(s.waiter),
    s' = { ...s, owner: RolledBack, waiter: Stopped, cleanupReady: true,
      root: if (s.now >= s.cutoff) Recoverable else Absent },
  }

  action step = any { start, startMonitor, complete, adopt, expire(false), interrupt(3), exhaust, rollback }

  action acceptStep = match s.owner {
    | NotStarted => start
    | Building => startMonitor
    | StartingMonitor => complete
    | _ => adopt
  }

  action stopDuringSetup(interrupted: bool, waitOutGrace: bool, holdMonitor: bool): bool =
    if (s.owner == NotStarted) start
    else if (s.owner == Building and s.waiter == Waiting and holdMonitor) startMonitor
    else if (s.waiter == Waiting) (if (interrupted) interrupt(3) else expire(false))
    else if (s.waiter == Stopping and waitOutGrace) exhaust
    else if (s.owner.in(Set(Building, StartingMonitor))) complete
    else rollback

  action graceStep = stopDuringSetup(false, false, false)
  action retainedStep = stopDuringSetup(false, true, false)
  action interruptGraceStep = stopDuringSetup(true, false, false)
  action interruptRetainedStep = stopDuringSetup(true, true, false)
  action monitorGraceStep = stopDuringSetup(false, false, true)
  action monitorRetainedStep = stopDuringSetup(false, true, true)
  action monitorInterruptedStep = stopDuringSetup(true, true, true)
  action interruptBeforeSetupStep = if (s.waiter == Waiting) interrupt(3) else exhaust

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
    (s.waiter == Accepted) == (s.owner == Transferred),
    (s.waiter == Accepted) implies (s.now < s.deadline and s.root == Present),
    (s.waiter == Accepted) implies (s.cause == NoStop),
    (s.cause == Interrupted) implies (s.cutoff < s.deadline + s.grace),
    (s.root == Recoverable) implies (s.cleanupReady and s.now >= s.cutoff),
  }
}
