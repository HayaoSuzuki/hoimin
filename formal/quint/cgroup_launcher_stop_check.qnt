module CgroupLauncherStopCheckSpec {
  const INTERRUPT_IS_FATAL: bool
  type Mode = Wait | Recheck
  type Observation = Stopped | Running | Interrupted | Lost
  type Outcome = Pending | Confirmed | StillRunning | MissingChild | TimedOut | UnexpectedInterrupt
  type Stage = Fresh | Observing | Finished
  type State = { stage: Stage, mode: Mode, initialRetries: int, remaining: int,
    observations: List[Observation], outcome: Outcome }
  var s: State

  action init = s' = { stage: Fresh, mode: Wait, initialRetries: 0, remaining: 0,
    observations: [], outcome: Pending }
  action begin(mode: Mode, retries: int): bool = all {
    s.stage == Fresh,
    s' = { ...s, stage: Observing, mode: mode, initialRetries: retries, remaining: retries },
  }
  action observe(observation: Observation): bool = all {
    s.stage == Observing,
    val outcome = match observation {
      | Stopped => Confirmed
      | Lost => MissingChild
      | Running => if (s.mode == Recheck) StillRunning else (if (s.remaining == 0) TimedOut else Pending)
      | Interrupted => if (INTERRUPT_IS_FATAL) UnexpectedInterrupt else (if (s.remaining == 0) TimedOut else Pending)
    }
    s' = { ...s, outcome: outcome, stage: if (outcome == Pending) Observing else Finished,
      remaining: if (outcome == Pending) s.remaining - 1 else s.remaining,
      observations: s.observations.append(observation) },
  }

  action scenario(mode: Mode, retries: int, observations: List[Observation]): bool = any {
    begin(mode, retries),
    all { s.stage == Observing, length(s.observations) < length(observations),
      observe(observations.nth(length(s.observations))) },
  }
  action interruptedWaitStep = scenario(Wait, 2, [Interrupted, Stopped])
  action interruptedRecheckStep = scenario(Recheck, 2, [Interrupted, Stopped])
  action recheckRunningStep = scenario(Recheck, 2, [Interrupted, Running])
  action lostAfterInterruptStep = scenario(Wait, 2, [Interrupted, Lost])
  action repeatedInterruptStep = scenario(Wait, 2, [Interrupted, Interrupted, Interrupted])
  action runningBeforeStoppedStep = scenario(Wait, 2, [Running, Stopped])
  action step = any {
    all {
      nondet mode = Set(Wait, Recheck).oneOf()
      nondet retries = 0.to(2).oneOf()
      begin(mode, retries),
    },
    all {
      nondet observation = Set(Stopped, Running, Interrupted, Lost).oneOf()
      observe(observation),
    },
  }

  val Safety = all {
    s.remaining >= 0,
    length(s.observations) <= s.initialRetries + 1,
    s.outcome != UnexpectedInterrupt,
    s.outcome == Confirmed implies s.observations.indices().exists(i => s.observations.nth(i) == Stopped),
    s.outcome == TimedOut implies s.remaining == 0,
  }
}

module CgroupLauncherStopCheck { import CgroupLauncherStopCheckSpec(INTERRUPT_IS_FATAL=false).* }
module CgroupLauncherStopCheckRejectsInterrupt { import CgroupLauncherStopCheckSpec(INTERRUPT_IS_FATAL=true).* }
