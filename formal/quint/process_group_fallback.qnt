module ProcessGroupFallbackSpec {
  const SIGNAL_FROM_SUPERVISOR_DROP: bool
  type Stage = Ready | SupervisorDisposed | Checked | Finished
  type Check = Owned | Lost | Unavailable
  type Input = { attached: bool, rootSignalSent: bool, check: Check }
  type State = { stage: Stage, input: Input, allowed: bool,
    supervisorSignals: bool, groupSignal: bool, rootSignal: bool }
  var s: State

  pure val live = { attached: true, rootSignalSent: false, check: Owned }
  action init = s' = { stage: Ready, input: live, allowed: false,
    supervisorSignals: false, groupSignal: false, rootSignal: false }

  action dispose(input: Input): bool = all {
    s.stage == Ready,
    s' = { ...s, input: input, stage: SupervisorDisposed,
      supervisorSignals: SIGNAL_FROM_SUPERVISOR_DROP and input.attached },
  }
  action check = all {
    s.stage == SupervisorDisposed,
    s' = { ...s, stage: Checked, allowed: s.input.check == Owned },
  }
  action finish = all {
    s.stage == Checked,
    s' = { ...s, stage: Finished, groupSignal: s.allowed and s.input.attached,
      rootSignal: s.allowed and not(s.input.rootSignalSent) },
  }
  action scenario(input: Input): bool = match s.stage {
    | Ready => dispose(input)
    | SupervisorDisposed => check
    | Checked => finish
    | Finished => all { s.stage == Ready, s' = s }
  }

  action liveGroupStep = scenario(live)
  action lostGroupStep = scenario({ ...live, check: Lost })
  action unknownGroupStep = scenario({ ...live, check: Unavailable })
  action unattachedStep = scenario({ ...live, attached: false })
  action rootAlreadySignalledStep = scenario({ ...live, rootSignalSent: true })
  action step = {
    nondet attached = Bool.oneOf()
    nondet rootSignalSent = Bool.oneOf()
    nondet ownership = Set(Owned, Lost, Unavailable).oneOf()
    scenario({ attached: attached, rootSignalSent: rootSignalSent, check: ownership })
  }

  val Safety = all {
    not(s.supervisorSignals),
    s.groupSignal implies (s.input.attached and s.input.check == Owned),
    s.rootSignal implies (not(s.input.rootSignalSent) and s.input.check == Owned),
    (s.stage == Finished and s.input.attached and s.input.check == Owned) implies s.groupSignal,
  }
}

module ProcessGroupFallback {
  import ProcessGroupFallbackSpec(SIGNAL_FROM_SUPERVISOR_DROP=false).*
}
module ProcessGroupFallbackSignalsFromSupervisor {
  import ProcessGroupFallbackSpec(SIGNAL_FROM_SUPERVISOR_DROP=true).*
}
