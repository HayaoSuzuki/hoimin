module CgroupPopulationDeadline {
  type Work = Kernel | Group | Enumerate | Members | Inspect | Pause
  type Outcome = Unprepared | Ready | Started | TimedOut
  type State = { work: Work, remaining: int, outcome: Outcome, delay: int }
  var s: State

  action init = s' = { work: Kernel, remaining: 0, outcome: Unprepared, delay: 0 }

  action prepare(work: Work, remaining: int): bool = all {
    s.outcome.in(Set(Unprepared, TimedOut)),
    s' = { work: work, remaining: remaining, outcome: Ready, delay: 0 },
  }

  action admit(legacy: bool): bool = all {
    s.outcome == Ready,
    val timedOut = s.remaining == 0 and (not(legacy) or s.work == Pause)
    val delay = if (s.work != Pause or timedOut) 0
      else if (legacy or s.remaining >= 10) 10 else s.remaining
    s' = { ...s, outcome: if (timedOut) TimedOut else Started, delay: delay },
  }

  action step = any {
    all {
      nondet work = Set(Kernel, Group, Enumerate, Members, Inspect, Pause).oneOf()
      nondet remaining = Set(0, 3, 10, 12).oneOf()
      prepare(work, remaining),
    },
    admit(false),
  }

  action scenario(work: Work, remaining: int, legacy: bool): bool =
    if (s.outcome == Unprepared) prepare(work, remaining)
    else if (s.outcome == Ready) admit(legacy)
    else s' = s

  action expiredKernelStep = scenario(Kernel, 0, false)
  action expiredEnumerateStep = scenario(Enumerate, 0, false)
  action expiredMemberStep = scenario(Members, 0, false)
  action shortPauseStep = scenario(Pause, 3, false)
  action fullPauseStep = scenario(Pause, 12, false)
  action retryStep =
    if (s.outcome == Unprepared) prepare(Kernel, 0)
    else if (s.outcome == TimedOut) prepare(Inspect, 12)
    else if (s.outcome == Ready) admit(false)
    else s' = s

  action legacyExpiryStep = scenario(Enumerate, 0, true)
  action legacyPauseStep = scenario(Pause, 3, true)

  val Safety = all {
    s.outcome == Started implies s.remaining > 0,
    s.outcome == TimedOut implies s.remaining == 0,
    s.delay <= s.remaining,
    s.delay <= 10,
    s.work != Pause implies s.delay == 0,
  }
}
