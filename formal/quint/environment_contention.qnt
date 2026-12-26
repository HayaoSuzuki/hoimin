// ProcessHandler::register_run and Pool::run. Each ticket is one call.
// Calls 0, 1 and 2 target the same worker. Call 3 is an independent peer.
module environment_contention {
  type Phase = Free | Submitted | Queued | Holding | Returning | Finished | Discarded
  type Reply = Pending | Unavailable | Reusable | Retired | Unstarted
  type Slot = Unused | Creating | Resetting | Dirty | Quarantined
  type Ticket = { phase: Phase, waiting: bool, reply: Reply }
  type State = { jobs: int -> Ticket, slot: int -> Slot, sealed: bool, active: int, index: int }
  pure val tickets = Set(0, 1, 2, 3)
  pure val workers = Set(0, 1)
  pure def worker(i: int): int = if (i == 3) 1 else 0
  var s: State
  action init = s' = { jobs: tickets.mapBy(_ => {phase: Free, waiting: false, reply: Pending}),
    slot: workers.mapBy(_ => Unused), active: 0, sealed: false, index: 0 }

  def job(i: int): Ticket = s.jobs.get(i)
  action update(i: int, t: Ticket, delta: int, slot: Slot): bool =
    s' = { ...s, jobs: s.jobs.set(i, t), active: s.active + delta,
      slot: s.slot.set(worker(i), slot), index: s.index + 1 }
  action submit(i: int): bool = all {
    job(i).phase == Free,
    update(i, {phase: Submitted, waiting: true, reply: Pending}, 1, s.slot.get(worker(i)))
  }
  action poll(i: int): bool = all {
    job(i).phase == Submitted,
    update(i, job(i).with("phase", Queued), 0, s.slot.get(worker(i)))
  }
  // Only dropping the unpolled future releases its registration. After
  // transfer the same operation also covers collecting a finished result.
  action leave(i: int): bool = all {
    job(i).waiting,
    val discard = job(i).phase == Submitted
    update(i, { ...job(i), waiting: false, phase: if (discard) Discarded else job(i).phase },
      if (discard) -1 else 0, s.slot.get(worker(i)))
  }
  action claim(i: int): bool = all {
    job(i).phase == Queued,
    val old = s.slot.get(worker(i))
    if (s.sealed or not(Set(Unused, Dirty).contains(old)))
      update(i, { ...job(i), phase: Returning, reply: Unavailable }, 0, old)
    else update(i, job(i).with("phase", Holding), 0, if (old == Unused) Creating else Resetting)
  }
  // The registry lock is released before the task's activity guard.
  action publish(i: int, ok: bool): bool = all {
    job(i).phase == Holding,
    update(i, { ...job(i), phase: Returning, reply: if (ok) Reusable else Retired },
      0, if (ok) Dirty else Quarantined)
  }
  action release(i: int): bool = all {
    job(i).phase == Returning,
    update(i, job(i).with("phase", Finished), -1, s.slot.get(worker(i)))
  }
  action seal = all { not(s.sealed), s' = { ...s, sealed: true, index: s.index + 1 } }

  def holders(w: int): Set[int] =
    tickets.filter(i => worker(i) == w and job(i).phase == Holding)
  def replied(w: int, r: Reply): bool =
    tickets.exists(i => worker(i) == w and job(i).reply == r)
  // Reconstruct the registry from the tasks. An unavailable response
  // contributes neither a handle nor a reset opportunity.
  def expected(w: int): Slot =
    if (replied(w, Retired)) Quarantined
    else if (holders(w).size() > 0) {
      if (replied(w, Reusable)) Resetting else Creating
    }
    else if (replied(w, Reusable)) Dirty else Unused
  def consistent(slots: int -> Slot): bool = all {
    s.active == tickets.filter(i => Set(Submitted, Queued, Holding, Returning).contains(job(i).phase)).size(),
    tickets.forall(i => all {
      job(i).phase == Submitted implies job(i).waiting,
      Set(Free, Discarded).contains(job(i).phase) implies not(job(i).waiting),
      (job(i).reply != Pending) iff Set(Returning, Finished).contains(job(i).phase)
    }),
    workers.forall(w => all {
      slots.get(w) == expected(w),
      holders(w).size() <= (if (replied(w, Retired)) 0 else 1),
      tickets.filter(i => worker(i) == w and job(i).reply == Retired).size() <= 1
    })
  }

  // Allow up to six actions per ticket, plus seal. A discarded ticket
  // omits four actions, a queued cancellation two, a refusal one.
  pure def remaining(t: Ticket): int = {
    val leaveCost = if (t.waiting) 1 else 0
    match t.phase {
      | Free => 6
      | Submitted => 5
      | Queued => 3 + leaveCost
      | Holding => 2 + leaveCost
      | Returning => 1 + leaveCost
      | Finished => leaveCost
      | Discarded => 0
    }
  }
  pure def skipped(t: Ticket): int =
    if (t.phase == Discarded) 4 else if (t.reply == Unstarted) 2
    else if (t.reply == Unavailable) 1 else 0

  // Ordinary work to zero guards after sealing, allowing an unpolled
  // future to be dropped. Unread results do not keep guards alive.
  pure def due(t: Ticket): int =
    if (Set(Queued, Holding).contains(t.phase)) 2
    else if (Set(Submitted, Returning).contains(t.phase)) 1 else 0
  val toQuiet = tickets.fold(0, (n, i) => n + due(job(i)))
  val limit = 6 * tickets.size() + 1
  val settled = s.sealed and tickets.forall(i =>
    Set(Finished, Discarded).contains(job(i).phase) and not(job(i).waiting))
  val complete = s.sealed and tickets.forall(i => all {
    job(i).phase == Finished, not(job(i).waiting), Set(Reusable, Retired).contains(job(i).reply)
  })
  def accounted(losses: int): bool = {
    val units = tickets.fold(0, (n, i) => n + remaining(job(i)) + skipped(job(i)))
    all {
      s.active <= toQuiet and toQuiet <= 2 * s.active,
      settled implies toQuiet == 0,
      s.index + losses + units + (if (s.sealed) 0 else 1) == limit,
      (s.index == limit) iff (complete and losses == 0)
    }
  }

  val Safety = consistent(s.slot) and accounted(0)

  val detached = tickets.exists(i => job(i).phase == Holding and not(job(i).waiting))
  val refused = tickets.exists(i => job(i).reply == Unavailable)
  val overlap = workers.forall(w => holders(w).size() == 1)
  val lateRelease = tickets.exists(i => job(i).phase == Returning and job(i).reply == Reusable
    and s.slot.get(worker(i)) == Resetting)
  val unread = tickets.exists(i => job(i).phase == Finished and job(i).waiting
    and job(i).reply == Reusable and s.slot.get(worker(i)) == Resetting)

  action advance(i: int): bool = any {
    submit(i), poll(i), leave(i), claim(i), publish(i, true), publish(i, false), release(i)
  }
  action work = any { advance(0), advance(1), advance(2), advance(3) }
  action step = any { work, work, work, work, seal }

  type Op = Submit(int) | Poll(int) | Leave(int) | Claim(int)
          | Accept(int) | Retire(int) | Release(int) | Seal
  action schedule(plan: List[Op]): bool =
    if (s.index < plan.length()) match plan.nth(s.index) {
      | Submit(i) => submit(i)
      | Poll(i) => poll(i)
      | Leave(i) => leave(i)
      | Claim(i) => claim(i)
      | Accept(i) => publish(i, true)
      | Retire(i) => publish(i, false)
      | Release(i) => release(i)
      | Seal => seal
    } else all { false, s' = s }

  // The second registration wins, loses its waiter, then beats a
  // conflicting call while the other worker is independently held.
  action reverseStep = schedule([
    Submit(0), Submit(1), Poll(1), Claim(1), Leave(1), Submit(3), Poll(3), Claim(3),
    Poll(0), Claim(0), Release(0), Leave(0), Accept(1), Release(1),
    Submit(2), Poll(2), Claim(2), Seal, Retire(3), Release(3), Leave(3),
    Accept(2), Release(2), Leave(2)])
  // Collecting the old result cannot unlock the current reset.
  action unreadStep = schedule([
    Submit(0), Poll(0), Claim(0), Accept(0), Release(0),
    Submit(1), Poll(1), Claim(1), Leave(0), Submit(2), Poll(2), Claim(2),
    Release(2), Leave(2), Submit(3), Seal, Leave(3), Retire(1), Release(1), Leave(1)])
  // A detached failure retires its worker. A seal refuses even the
  // already registered peer that has never reserved a handle.
  action retiredStep = schedule([
    Submit(0), Poll(0), Leave(0), Claim(0), Retire(0), Release(0),
    Submit(1), Poll(1), Claim(1), Release(1), Leave(1), Submit(2), Leave(2),
    Submit(3), Seal, Poll(3), Claim(3), Release(3), Leave(3)])
  // Another task can reserve after publication, before guard release.
  action gapStep = schedule([
    Submit(0), Poll(0), Claim(0), Accept(0), Submit(1), Poll(1), Claim(1),
    Release(0), Leave(0), Submit(2), Poll(2), Leave(2), Accept(1), Claim(2),
    Release(1), Leave(1), Submit(3), Poll(3), Claim(3), Retire(2), Seal,
    Accept(3), Release(2), Release(3), Leave(3)])

  // Negative control. The waiter does not own the supervisor's guard.
  action releaseOnDropStep =
    if (s.index < 4) reverseStep
    else update(1, job(1).with("waiting", false), -1, s.slot.get(0))
}
