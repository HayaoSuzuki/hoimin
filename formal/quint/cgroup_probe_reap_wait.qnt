module CgroupProbeReapWait {
  type Phase = New | Observe | Wait | Done
  type Poll = Running | Reaped | Unwaitable | PollError
  type Wake = Readable | NoEvent | Interrupted | Unavailable
  type Signal = Sent | Gone | Denied
  type Outcome = Pending | Settled | TimedOut | WaitFailed | SignalFailed
  type State = { phase: Phase, descriptor: bool, remaining: int, signal: Signal,
    outcome: Outcome, polls: List[Poll], wakes: List[Wake], pauses: List[int],
    ignoredDescriptor: bool, exceededBudget: bool }
  var s: State

  action init = s' = { phase: New, descriptor: false, remaining: 0, signal: Sent,
    outcome: Pending, polls: [], wakes: [], pauses: [],
    ignoredDescriptor: false, exceededBudget: false }

  action start(descriptor: bool, remaining: int, signal: Signal): bool = all {
    s.phase == New,
    s' = { ...s, phase: Observe, descriptor: descriptor, remaining: remaining, signal: signal },
  }

  pure def failure(signal: Signal, fallback: Outcome): Outcome =
    if (signal == Denied) SignalFailed else fallback

  action observe(poll: Poll): bool = all {
    s.phase == Observe,
    val outcome = match poll {
      | Reaped => Settled
      | Unwaitable => Settled
      | PollError => failure(s.signal, WaitFailed)
      | Running => if (s.remaining == 0) failure(s.signal, TimedOut) else Pending
    }
    s' = { ...s, phase: if (outcome == Pending) Wait else Done,
      outcome: outcome, polls: s.polls.append(poll) },
  }

  action waitDescriptor(wake: Wake): bool = all {
    s.phase == Wait, s.descriptor, s.remaining > 0,
    val left = if (wake == NoEvent) 0 else s.remaining - 1
    val needsNewWait = wake.in(Set(Interrupted, Unavailable))
    val outcome = if (needsNewWait and left == 0) failure(s.signal, TimedOut) else Pending
    s' = { ...s,
      phase: if (outcome != Pending) Done else if (needsNewWait) Wait else Observe,
      descriptor: wake == Interrupted, remaining: left, outcome: outcome, wakes: s.wakes.append(wake) },
  }

  action pause(legacy: bool): bool = all {
    s.phase == Wait, s.remaining > 0, not(s.descriptor) or legacy,
    val delay = if (legacy or s.remaining > 5) 5 else s.remaining
    s' = { ...s, phase: Observe, remaining: if (delay > s.remaining) 0 else s.remaining - delay,
      pauses: s.pauses.append(delay), ignoredDescriptor: s.descriptor, exceededBudget: delay > s.remaining },
  }

  action step = any {
    all {
      nondet descriptor = Bool.oneOf()
      nondet remaining = Set(3, 8).oneOf()
      nondet signal = Set(Sent, Gone, Denied).oneOf()
      start(descriptor, remaining, signal),
    },
    all { nondet poll = Set(Running, Reaped, Unwaitable, PollError).oneOf(); observe(poll) },
    all { nondet wake = Set(Readable, NoEvent, Interrupted, Unavailable).oneOf(); waitDescriptor(wake) },
    pause(false),
  }

  action readyStep =
    if (s.phase == New) start(true, 8, Denied)
    else if (s.phase == Observe) observe(if (s.polls.length() == 0) Running else Reaped)
    else if (s.phase == Wait) waitDescriptor(if (s.wakes.length() == 0) Interrupted else Readable)
    else s' = s

  action descriptorTimeoutStep =
    if (s.phase == New) start(true, 3, Gone)
    else if (s.phase == Observe) observe(Running)
    else if (s.phase == Wait) waitDescriptor(NoEvent)
    else s' = s

  action fallbackStep =
    if (s.phase == New) start(true, 3, Sent)
    else if (s.phase == Observe) observe(if (s.pauses.length() == 0) Running else Unwaitable)
    else if (s.phase == Wait) (if (s.descriptor) waitDescriptor(Unavailable) else pause(false))
    else s' = s

  action shortPauseStep =
    if (s.phase == New) start(false, 3, Sent)
    else if (s.phase == Observe) observe(Running)
    else if (s.phase == Wait) pause(false)
    else s' = s

  action signalFailureStep =
    if (s.phase == New) start(true, 8, Denied)
    else if (s.phase == Observe) observe(PollError)
    else s' = s

  action waitFailureStep =
    if (s.phase == New) start(true, 8, Gone)
    else if (s.phase == Observe) observe(PollError)
    else s' = s

  action legacyStep =
    if (s.phase == New) start(true, 3, Sent)
    else if (s.phase == Observe) observe(Running)
    else if (s.phase == Wait) pause(true)
    else s' = s

  val Safety = all {
    not(s.ignoredDescriptor),
    not(s.exceededBudget),
    s.outcome == Settled implies
      s.polls.foldl(false, (found, poll) => found or poll.in(Set(Reaped, Unwaitable))),
    s.outcome == SignalFailed implies s.signal == Denied,
    s.outcome.in(Set(TimedOut, WaitFailed)) implies s.signal != Denied,
    s.outcome == TimedOut implies s.remaining == 0,
  }
}
