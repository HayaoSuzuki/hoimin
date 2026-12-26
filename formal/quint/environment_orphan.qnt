// Two pending destroys after acquisition and a clean drain. Observe the
// registry separately from the outer cleanup task's activity guard.
// An interruption occurs at entry or after reap but before output join.
module environment_orphan {
  type Issue = Deferred | Awaiting | Clean | Rejected | Failed
  type Owner = Ready | Spent | Absent
  type Entry = { issue: Issue, active: bool, registered: int, starts: int, cutoffs: int }
  type Registry = { owner: Owner, lostOutput: bool, slots: int -> Entry, index: int }
  pure val workers = Set(0, 1)
  pure val fresh = { issue: Deferred, active: false, registered: 0, starts: 0, cutoffs: 0 }
  var s: Registry
  action init = s' = { owner: Ready, lostOutput: false, slots: workers.mapBy(_ => fresh), index: 0 }
  def slot(i: int): Entry = s.slots.get(i)
  def pending(i: int): bool = slot(i).issue == Deferred
  def orphan(i: int): bool = not(slot(i).active) and slot(i).issue == Awaiting
  val active = workers.filter(i => slot(i).active).size()
  val returned = workers.exists(i => pending(i))
  val ready = active == 0 and returned and not(s.lostOutput)

  // Omit acquisitions that cannot produce a grant. An owner can stop
  // waiting while any number of its registered tasks survive.
  action acquire = all { s.owner == Absent, ready, s' = { ...s, owner: Ready, index: s.index + 1 } }
  action leave = all { s.owner == Spent, s' = { ...s, owner: Absent, index: s.index + 1 } }
  action submit = all {
    s.owner == Ready, ready,
    s' = { ...s, owner: Spent, index: s.index + 1, slots: workers.mapBy(i =>
      if (pending(i)) { ...slot(i), issue: Awaiting, active: true, registered: slot(i).registered + 1 }
      else slot(i)) }
  }

  action change(i: int, v: Entry): bool = all {
    slot(i).active, s' = { ...s, index: s.index + 1, slots: s.slots.set(i, v) }
  }
  action cutoff(i: int): bool = all {
    slot(i).starts == 0,
    change(i, { ...slot(i), issue: Deferred, active: false, cutoffs: slot(i).cutoffs + 1 })
  }
  action reject(i: int): bool = all {
    slot(i).starts == 0, change(i, { ...slot(i), issue: Rejected, active: false })
  }
  action start(i: int): bool = all {
    slot(i).starts == 0, change(i, slot(i).with("starts", 1))
  }
  action finish(i: int, ok: bool): bool = all {
    slot(i).starts == 1, change(i, { ...slot(i), issue: if (ok) Clean else Failed, active: false })
  }
  action disappear(i: int, renew: bool): bool = all {
    slot(i).active,
    val issue = if (renew) Deferred else slot(i).issue
    s' = { ...s, index: s.index + 1, lostOutput: s.lostOutput or slot(i).starts == 1,
      slots: s.slots.set(i, { ...slot(i), active: false, issue: issue }) }
  }
  action local(i: int): bool = any {
    cutoff(i), reject(i), start(i), finish(i, true), finish(i, false), disappear(i, false)
  }
  action step = any { acquire, submit, leave, local(0), local(1) }

  val missing = workers.exists(i => orphan(i))
  val stopped = active == 0 and not(returned)
  val finalReports = workers.forall(i => not(Set(Deferred, Awaiting).contains(slot(i).issue)))
  val mayStop = not(s.lostOutput) or not(returned)
  val mayFinish = mayStop and not(missing)
  val mayClear = mayFinish and workers.forall(i => not(Set(Rejected, Failed).contains(slot(i).issue)))
  val blocked = not(mayStop) and active == 0
  val retryPeer = workers.exists(i => orphan(i) and slot(i).starts == 0 and
    slot(1-i).registered > slot(i).registered)
  val idleMissing = stopped and missing
  val recovered = finalReports and mayClear and workers.exists(i => slot(i).registered > 1)
  val doubleLoss = workers.forall(i => orphan(i))
  val RegistrySafety = all {
    finalReports iff (stopped and not(missing)),
    s.lostOutput iff workers.exists(i => orphan(i) and slot(i).starts == 1),
    s.lostOutput implies not(mayFinish),
    workers.forall(i => {
      val x = slot(i)
      all {
        x.registered == x.cutoffs + (if (pending(i)) 0 else 1),
        x.starts >= 0 and x.starts <= 1,
        x.active implies x.issue == Awaiting,
        Set(Deferred, Rejected).contains(x.issue) implies x.starts == 0,
        Set(Clean, Failed).contains(x.issue) implies x.starts == 1,
        orphan(i) implies (x.registered > 0 and not(mayClear))
      }
    })
  }

  val Safety = (s.owner == Ready implies ready) and RegistrySafety

  type Op = Acquire | Submit | Leave | Cutoff(int) | Start(int) | Finish(int) | Lose(int)
  action schedule(plan: List[Op]): bool =
    if (s.index < plan.length()) match plan.nth(s.index) {
      | Acquire => acquire
      | Submit => submit
      | Leave => leave
      | Cutoff(i) => cutoff(i)
      | Start(i) => start(i)
      | Finish(i) => finish(i, true)
      | Lose(i) => disappear(i, false)
    } else all { false, s' = s }

  pure val entry = [Submit, Leave, Cutoff(1)]
  pure val joined = [Submit, Leave, Start(0), Cutoff(1)]
  pure val retry = [Acquire, Submit, Start(1), Finish(1), Leave]
  action entryLossStep = schedule(entry.concat([Lose(0)]).concat(retry))
  action joinLossStep = schedule(joined.concat([Lose(0)]))
  action entryControlStep = schedule(entry.concat([Cutoff(0), Acquire, Submit,
    Start(0), Finish(0), Start(1), Finish(1), Leave]))
  action joinControlStep = schedule(joined.concat([Finish(0)]).concat(retry))
  action renewMissingStep = if (s.index == 3) disappear(0, true) else schedule(entry)
}
