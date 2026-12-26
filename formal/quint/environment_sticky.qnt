// Two independent Acquire loads in ProcessHandler::completion_evidence.
// Only complete non-cancelled test receipts in this projection. Failures
// come from the shared supervisor and do not close the reservation gate.
module environment_sticky {
  import environment_contention as C from "./environment_contention"

  type AtFailure = Unmarked | Published | Eligible | Missed | Unclaimed
  type Reads = { count: int, reap: bool, output: bool }
  type Flags = { reap: bool, output: bool, checks: int -> Reads, cut: int -> AtFailure }
  var flags: Flags
  pure val empty = { count: 0, reap: false, output: false }
  action init = all { C::init, flags' = { reap: false, output: false,
    checks: C::tickets.mapBy(_ => empty), cut: C::tickets.mapBy(_ => Unmarked) } }
  val lost = flags.reap or flags.output
  def check(i: int): Reads = flags.checks.get(i)
  def completed(i: int): bool = Set(C::Reusable, C::Retired).contains(C::job(i).reply)
  def held(i: int): bool = C::job(i).phase == C::Holding
  def permitted(i: int): bool = check(i).count == 2 and not(check(i).reap or check(i).output)
  def reached(i: int, reap: bool): AtFailure =
    if (completed(i)) Published
    else if (not(held(i))) Unclaimed
    else if (check(i).count >= (if (reap) 1 else 2)) Eligible
    else Missed

  action lose(reap: bool): bool = all {
    not(C::settled),
    not(if (reap) flags.reap else flags.output),
    C::s' = C::s,
    flags' = { ...flags, reap: flags.reap or reap, output: flags.output or not(reap),
      cut: if (lost) flags.cut else C::tickets.mapBy(i => reached(i, reap)) }
  }
  action load(i: int): bool = all {
    held(i), check(i).count < 2, C::s' = C::s,
    val fresh = if (check(i).count == 0) { count: 1, reap: flags.reap, output: false }
      else { count: 2, reap: check(i).reap, output: flags.output }
    flags' = flags.with("checks", flags.checks.set(i, fresh))
  }
  action keep = flags' = flags
  action verdict(i: int): bool = all {
    check(i).count == 2, C::publish(i, permitted(i)), keep
  }
  action advance(i: int): bool = any {
    all { any { C::submit(i), C::poll(i), C::claim(i), C::release(i), C::leave(i) }, keep },
    load(i), verdict(i)
  }
  action work = any { advance(0), advance(1), advance(2), advance(3) }
  action stop = all { C::seal, keep }
  action step = any { work, work, work, work, work, work, stop, lose(true), lose(false) }

  // Count winners from the actual jobs, independently of the flag loads.
  def later(w: int): Set[int] = C::tickets.filter(i => C::worker(i) == w and
    flags.cut.get(i) == Unclaimed and (held(i) or completed(i)))
  def late(w: int): Set[int] = C::tickets.filter(i => C::worker(i) == w and
    flags.cut.get(i) == Eligible and C::job(i).reply == C::Reusable)
  val position = C::s.index + C::tickets.fold(0, (n, i) => n + check(i).count)
    + (if (flags.reap) 1 else 0) + (if (flags.output) 1 else 0)
  val limit = 8 * C::tickets.size() + 3
  val Safety = all {
    C::Safety, position <= limit,
    (position == limit) iff (C::complete and flags.reap and flags.output),
    C::workers.forall(w => later(w).size() <= 1 and late(w).size() <= 1),
    C::tickets.forall(i => all {
      (flags.cut.get(i) == Unmarked) iff not(lost),
      check(i).count > 0 implies (completed(i) or held(i)),
      check(i).reap implies flags.reap, check(i).output implies flags.output,
      completed(i) implies check(i).count == 2,
      C::job(i).reply == C::Reusable implies permitted(i),
      C::job(i).reply == C::Retired implies not(permitted(i)),
      Set(Missed, Unclaimed).contains(flags.cut.get(i)) implies C::job(i).reply != C::Reusable
    })
  }
  val splitRead = flags.reap and C::tickets.exists(i =>
    held(i) and check(i).count == 1 and not(check(i).reap))
  val bothLate = C::workers.forall(w => late(w).size() == 1)
  val saturated = C::workers.exists(w => later(w).size() == 1 and late(w).size() == 1)
  val afterLoss = C::workers.forall(w => later(w).size() == 1)
  val bothFailed = flags.reap and flags.output
  val settled = C::settled
  val longest = position == limit

  type Op = Start(int) | Poll(int) | Claim(int) | Read(int) | Publish(int) | Release(int)
    | Leave(int) | ReapFailure | OutputFailure | Seal
  action schedule(plan: List[Op]): bool =
    if (position < plan.length()) match plan.nth(position) {
      | Start(i) => all { C::submit(i), keep }
      | Poll(i) => all { C::poll(i), keep }
      | Claim(i) => all { C::claim(i), keep }
      | Read(i) => load(i)
      | Publish(i) => verdict(i)
      | Release(i) => all { C::release(i), keep }
      | Leave(i) => all { C::leave(i), keep }
      | ReapFailure => lose(true)
      | OutputFailure => lose(false)
      | Seal => stop
    } else all { false, keep, C::s' = C::s }

  pure def start(i: int): List[Op] = [Start(i), Poll(i), Claim(i)]
  pure def finish(i: int): List[Op] = [Read(i), Read(i), Publish(i), Release(i), Leave(i)]
  pure val refused = start(2).concat([Release(2), Leave(2), Seal])

  // Both holders sampled the first flag before the peer's failure.
  action betweenStep = schedule(start(0).concat(start(3)).concat([
    Read(0), Read(3), ReapFailure, Read(0), Publish(0), Release(0),
    Read(3), Publish(3), Release(3), Leave(3)]).concat(start(1)).concat([Leave(0)])
    .concat(finish(1)).concat(refused))
  // One holder has completed both loads. The other still needs output.
  action splitStep = schedule(start(0).concat(start(3)).concat([
    Read(0), Read(0), Read(3), OutputFailure, Read(3), Publish(3), Release(3), Leave(3),
    Publish(0), Release(0), Leave(0)]).concat(start(1)).concat(finish(1)).concat(refused))

  // Observable barriers before a first claim, after a result, and while
  // a reset and an independent create are both in progress.
  action beforeStep = schedule([ReapFailure].concat(start(0)).concat(start(3))
    .concat(finish(0)).concat(finish(3)).concat(start(1)).concat([Release(1), Leave(1)])
    .concat(refused))
  action unreadStep = schedule(start(0).concat([Read(0), Read(0), Publish(0), Release(0), OutputFailure])
    .concat(start(1)).concat(start(3)).concat([Leave(0)])
    .concat(finish(3)).concat(finish(1)).concat(refused))
  action overlapStep = schedule(start(0).concat(finish(0)).concat(start(1)).concat(start(3))
    .concat([ReapFailure, OutputFailure]).concat(finish(1)).concat(finish(3)).concat(refused))
  action longestStep = schedule(start(0).concat(finish(0)).concat(start(1)).concat(finish(1))
    .concat(start(2)).concat(start(3)).concat([OutputFailure, ReapFailure])
    .concat(finish(2)).concat(finish(3)).concat([Seal]))

  // A stale output load violates the independently recorded cut.
  action staleStep = if (position == 5) all {
    C::s' = C::s, flags' = flags.with("checks", flags.checks.set(0, empty.with("count", 2)))
  } else schedule(start(0).concat([Read(0), OutputFailure, Read(0), Publish(0)]))
}
