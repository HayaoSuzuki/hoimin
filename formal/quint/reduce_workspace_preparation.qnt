module ReduceWorkspacePreparation {
  type Owner = NotStarted | Building | Ready | RolledBack | Transferred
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
    s.owner == Building,
    s' = { ...s, owner: Ready },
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

  action step = any { start, complete, adopt, expire(false), interrupt(3), exhaust, rollback }

  action acceptStep = if (s.owner == NotStarted) start else if (s.owner == Building) complete else adopt

  action stopDuringSetup(interrupted: bool, waitOutGrace: bool): bool =
    if (s.owner == NotStarted) start
    else if (s.waiter == Waiting) (if (interrupted) interrupt(3) else expire(false))
    else if (s.waiter == Stopping and waitOutGrace) exhaust
    else if (s.owner == Building) complete
    else rollback

  action graceStep = stopDuringSetup(false, false)
  action retainedStep = stopDuringSetup(false, true)
  action interruptGraceStep = stopDuringSetup(true, false)
  action interruptRetainedStep = stopDuringSetup(true, true)
  action interruptBeforeSetupStep = if (s.waiter == Waiting) interrupt(3) else exhaust

  action prematureReadyStep = if (s.owner == NotStarted) start else expire(true)

  val Safety = all {
    s.cleanupReady implies (s.owner == RolledBack),
    (s.waiter == Accepted) == (s.owner == Transferred),
    (s.waiter == Accepted) implies (s.now < s.deadline and s.root == Present),
    (s.waiter == Accepted) implies (s.cause == NoStop),
    (s.cause == Interrupted) implies (s.cutoff < s.deadline + s.grace),
    (s.root == Recoverable) implies (s.cleanupReady and s.now >= s.cutoff),
  }
}
