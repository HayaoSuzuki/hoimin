module ReduceWorkspacePreparation {
  type Owner = NotStarted | Building | Ready | RolledBack | Transferred
  type Waiter = Waiting | Stopping | Stopped | Accepted
  type Root = Absent | Present | Recoverable
  type Setup = { owner: Owner, waiter: Waiter, root: Root, now: int,
    deadline: int, grace: int, cleanupReady: bool }

  var s: Setup

  action init = s' = { owner: NotStarted, waiter: Waiting, root: Absent,
    now: 0, deadline: 10, grace: 2, cleanupReady: false }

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
    s' = { ...s, waiter: Stopping, now: s.deadline,
      cleanupReady: markEarly and s.root == Present },
  }

  action exhaust = all {
    s.waiter == Stopping,
    s' = { ...s, waiter: Stopped, now: s.deadline + s.grace },
  }

  action rollback = all {
    s.owner == Ready and Set(Stopping, Stopped).contains(s.waiter),
    s' = { ...s, owner: RolledBack, waiter: Stopped, cleanupReady: true,
      root: if (s.now >= s.deadline + s.grace) Recoverable else Absent },
  }

  action step = any { start, complete, adopt, expire(false), exhaust, rollback }

  action acceptStep = if (s.owner == NotStarted) start else if (s.owner == Building) complete else adopt

  action graceStep =
    if (s.owner == NotStarted) start
    else if (s.waiter == Waiting) expire(false)
    else if (s.owner == Building) complete
    else rollback

  action retainedStep =
    if (s.owner == NotStarted) start
    else if (s.waiter == Waiting) expire(false)
    else if (s.waiter == Stopping) exhaust
    else if (s.owner == Building) complete
    else rollback

  action prematureReadyStep = if (s.owner == NotStarted) start else expire(true)

  val Safety = all {
    s.cleanupReady implies (s.owner == RolledBack),
    (s.waiter == Accepted) == (s.owner == Transferred),
    (s.waiter == Accepted) implies (s.now < s.deadline and s.root == Present),
    (s.root == Recoverable) implies (s.cleanupReady and s.now >= s.deadline + s.grace),
  }
}
