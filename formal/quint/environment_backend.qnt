// The shutdown owner and the permit held by a blocking backend close
// have distinct lifetimes. Start just after a clean first acquisition.
// A cutoff consumes the current owner's budget. Later owners get a
// fresh budget only after prior cleanup tasks have left.
module environment_backend {
  import environment_orphan as O from "./environment_orphan"

  type Phase = Free | Queued | Running
  type Backend = { phase: Phase, waiting: bool, expired: bool, attempts: int, done: int, misses: int }
  var b: Backend
  pure val initial = { phase: Free, waiting: false, expired: false, attempts: 0, done: 0, misses: 0 }
  action init = all { O::init, b' = initial }
  val owns = O::s.owner != O::Absent
  val quiet = O::active == 0
  val walked = O::s.owner == O::Spent or (owns and not(O::ready))
  val mayClose = quiet and walked and not(b.expired)
  val detached = b.phase == Running and not(b.waiting)

  action keep = b' = b
  action same = O::s' = O::s.with("index", O::s.index + 1)
  action enter = all {
    not(owns), quiet, b.attempts < 2,
    O::s' = { ...O::s, owner: O::Ready, index: O::s.index + 1 },
    b' = b.with("expired", false)
  }
  action grant = all { not(b.expired), O::submit, keep }
  action returned(i: int): bool = all { O::cutoff(i), b' = b.with("expired", true) }
  // Another task may already have passed its final clock check.
  action launch(i: int): bool = all { O::start(i), keep }
  action local(i: int): bool = any {
    returned(i), launch(i),
    all { any { O::reject(i), O::finish(i, true), O::finish(i, false), O::disappear(i, false) }, keep }
  }

  // A queued close can be cancelled. A running call keeps its permit.
  action absent = O::s' = { ...O::s, owner: O::Absent, index: O::s.index + 1 }
  action drop = all {
    owns, walked, absent,
    b' = { ...b, waiting: false, phase: if (b.phase == Queued) Free else b.phase }
  }
  action queue(renew: bool): bool = all {
    b.phase == Free, quiet, walked, renew or not(b.expired), same,
    b' = { ...b, phase: Queued, waiting: true, expired: false }
  }
  action expire = all {
    owns, walked, not(b.expired), same, b' = b.with("expired", true)
  }
  action begin = all {
    b.phase == Queued, not(b.expired), same,
    b' = { ...b, phase: Running, attempts: b.attempts + 1 }
  }
  action release = all {
    b.phase == Running,
    if (b.waiting) absent else same,
    b' = { ...b, phase: Free, waiting: false, done: b.done + 1 }
  }
  action miss(forget: bool): bool = all {
    mayClose, detached, absent,
    b' = { ...b, misses: b.misses + 1, attempts: b.attempts + (if (forget) 1 else 0) }
  }

  action step = any {
    enter, grant, local(0), local(1), drop, queue(false), begin, release, miss(false), expire
  }
  val Safety = all {
    O::RegistrySafety,
    b.waiting implies owns,
    b.phase == Queued implies b.waiting,
    b.phase == Free implies not(b.waiting),
    b.attempts == b.done + (if (b.phase == Running) 1 else 0),
    b.attempts <= 2,
    (b.phase != Free or b.attempts > 0) implies (quiet and not(O::ready))
  }
  val expiredGrant = b.expired and quiet and O::ready and owns
  val closeBlocked = b.phase == Running and O::blocked
  val closeMissing = b.phase == Running and O::missing and not(O::s.lostOutput)
  val waited = b.misses > 0
  val retried = b.done == 2
  val late = b.phase == Queued and b.expired

  type Op = Submit | Enter | Leave | Cutoff(int) | Start(int) | Finish(int) | Lose(int)
    | Queue | Begin | Release | Miss | Renew
  action schedule(plan: List[Op]): bool =
    if (O::s.index < plan.length()) match plan.nth(O::s.index) {
      | Submit => grant
      | Enter => enter
      | Leave => drop
      | Cutoff(i) => returned(i)
      | Start(i) => launch(i)
      | Finish(i) => all { O::finish(i, true), keep }
      | Lose(i) => all { O::disappear(i, false), keep }
      | Queue => queue(false)
      | Begin => begin
      | Release => release
      | Miss => miss(false)
      | Renew => queue(true)
    } else all { false, keep, O::s' = O::s }

  pure val entry = [Submit, Leave, Cutoff(1)]
  pure val joined = [Submit, Leave, Start(0), Cutoff(1)]
  pure val retry = [Enter, Submit, Start(1), Finish(1)]
  pure val close = [Queue, Begin, Leave, Enter, Miss, Release, Enter, Queue, Begin, Release]
  pure val first = entry.concat([Lose(0)]).concat(retry)
  pure val blocked = joined.concat([Lose(0), Enter])
  pure val both = entry.concat([Cutoff(0), Enter, Submit, Start(0), Finish(0), Start(1), Finish(1)])
  pure val second = joined.concat([Finish(0)]).concat(retry)
  pure val expired = [Submit, Cutoff(0), Cutoff(1)]
  action entryLossStep = schedule(first.concat(close))
  action entryControlStep = schedule(both.concat(close))
  action joinLossStep = schedule(blocked.concat(close))
  action joinControlStep = schedule(second.concat(close))
  action cutoffStep = schedule(expired.concat([Leave, Enter, Submit, Start(0), Finish(0), Start(1),
    Finish(1)]).concat(close))
  action splitStep = schedule(expired.concat([Renew]))
}
