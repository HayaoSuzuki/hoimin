module ReduceRootCleanupIo {
  type Work = Unstarted | Marking | Ready | Removing | Retained | Removed
  type Waiter = Waiting | Unconfirmed | Settled
  type Reading = NoReading | Refused | IncludesRoot | OutputOnly
  type State = { work: Work, waiter: Waiter, prior: int, exit: int, now: int, cutoff: int,
    quiescent: bool, monitorJoined: bool, childrenReleased: bool, marker: bool,
    claimedAt: int, interrupted: bool, reading: Reading }

  var s: State

  action init = s' = { work: Unstarted, waiter: Waiting, prior: 4, exit: 4, now: 0,
    cutoff: 10, quiescent: false, monitorJoined: false, childrenReleased: false,
    marker: false, claimedAt: -1, interrupted: false, reading: NoReading }

  action release(quiescent: bool, monitorJoined: bool): bool = all {
    s.work == Unstarted and s.waiter == Waiting and not(s.childrenReleased),
    s' = { ...s, quiescent: quiescent, monitorJoined: monitorJoined,
      childrenReleased: quiescent and monitorJoined,
      work: if (quiescent and monitorJoined) Marking else Retained,
      waiter: if (quiescent and monitorJoined) Waiting else Settled },
  }

  action readiness = all {
    s.work == Marking,
    s' = { ...s, marker: true, work: Ready },
  }

  action beginRemoval = all {
    s.work == Ready and s.waiter == Waiting and s.now < s.cutoff,
    s' = { ...s, work: Removing, claimedAt: s.now },
  }

  action finishRemoval(clean: bool): bool = all {
    s.work == Removing,
    s' = { ...s, work: if (clean) Removed else Retained,
      waiter: if (s.waiter == Waiting) Settled else s.waiter },
  }

  action shorten = all {
    s.waiter == Waiting and not(s.interrupted),
    s' = { ...s, interrupted: true, cutoff: if (s.now + 2 < s.cutoff) s.now + 2 else s.cutoff },
  }

  action expire(wait: bool): bool = all {
    s.waiter == Waiting,
    s' = { ...s, now: s.cutoff, waiter: if (wait) Waiting else Unconfirmed },
  }

  action measure(blind: bool): bool = all {
    s.waiter != Waiting and s.reading == NoReading,
    s' = { ...s, reading: if (s.waiter == Unconfirmed and not(blind)) Refused
      else if (s.work == Removed) OutputOnly else IncludesRoot },
  }

  action step = any { release(true, true), release(true, false), release(false, true),
    readiness, beginRemoval, finishRemoval(true), finishRemoval(false), shorten,
    expire(false), measure(false) }

  action held(removing: bool, interrupt: bool, wait: bool, blind: bool): bool =
    if (s.work == Unstarted) release(true, true)
    else if (removing and s.work == Marking and s.waiter == Waiting) readiness
    else if (removing and s.work == Ready and s.waiter == Waiting) beginRemoval
    else if (interrupt and not(s.interrupted) and s.waiter == Waiting) shorten
    else if (s.waiter == Waiting) expire(wait)
    else if (s.reading == NoReading) measure(blind)
    else s' = s

  action heldMarkerStep = held(false, false, false, false)
  action heldRemovalStep = held(true, false, false, false)
  action interruptedRemovalStep = held(true, true, false, false)
  action waitsForIoStep = held(false, false, true, false)
  action readsWhilePendingStep = held(true, false, false, true)
  action lateMarkerStep = if (s.work == Marking and s.waiter == Unconfirmed) readiness
    else heldMarkerStep

  action settledStep = match s.work {
    | Unstarted => release(true, true)
    | Marking => readiness
    | Ready => beginRemoval
    | Removing => finishRemoval(true)
    | _ => if (s.reading == NoReading) measure(false) else s' = s
  }

  val Safety = all {
    s.exit == s.prior,
    s.waiter == Waiting implies s.now < s.cutoff,
    s.childrenReleased implies (s.quiescent and s.monitorJoined),
    s.marker implies s.childrenReleased,
    s.claimedAt >= 0 implies (s.marker and s.claimedAt < s.cutoff),
    s.waiter == Unconfirmed implies s.reading.in(Set(NoReading, Refused)),
    s.reading == OutputOnly implies (s.work == Removed and s.waiter == Settled),
  }
}
