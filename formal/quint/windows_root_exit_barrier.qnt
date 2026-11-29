module WindowsRootExitBarrier {
  type Stage = Initial | Probing | Waiting | Rechecking | Done
  type Registry = Registered | ExitRecorded | DrainFailed | ExitThenDrainFailed
  type Wait = NoSignal | Signaled | WaitError
  type Outcome = Pending | Confirmed | BeforeDrainError | MissingHandle | WaitFailed |
    AfterDrainError | TimedOut
  type State = { stage: Stage, before: Registry, haveHandle: bool, wait: Wait, after: Registry,
    probed: bool, waited: bool, rechecked: bool, retained: bool, outcome: Outcome }
  var s: State

  pure def exitRecorded(registry: Registry): bool =
    registry.in(Set(ExitRecorded, ExitThenDrainFailed))

  pure def drainFailed(registry: Registry): bool =
    registry.in(Set(DrainFailed, ExitThenDrainFailed))

  action init = s' = { stage: Initial, before: Registered, haveHandle: false, wait: NoSignal,
    after: Registered, probed: false, waited: false, rechecked: false, retained: true, outcome: Pending }

  action begin(registry: Registry, haveHandle: bool, legacy: bool): bool = all {
    s.stage == Initial,
    val initialProbe = drainFailed(registry) and haveHandle and not(legacy)
    val outcome = if (exitRecorded(registry)) Confirmed
      else if (initialProbe) Pending
      else if (drainFailed(registry)) BeforeDrainError
      else if (not(haveHandle)) MissingHandle else Pending
    s' = { ...s, before: registry, haveHandle: haveHandle,
      stage: if (outcome != Pending) Done else if (initialProbe) Probing else Waiting,
      retained: not(exitRecorded(registry)), outcome: outcome },
  }

  action probe(result: Wait): bool = all {
    s.stage == Probing,
    s' = { ...s, wait: result, probed: true, stage: Done,
      outcome: if (result == Signaled) Confirmed else BeforeDrainError },
  }

  action wait(result: Wait, legacy: bool): bool = all {
    s.stage == Waiting,
    val stop = legacy and result == WaitError
    s' = { ...s, wait: result, waited: true,
      stage: if (stop) Done else Rechecking, outcome: if (stop) WaitFailed else Pending },
  }

  action recheck(registry: Registry): bool = all {
    s.stage == Rechecking,
    val outcome = if (exitRecorded(registry) or s.wait == Signaled) Confirmed
      else if (s.wait == WaitError) WaitFailed
      else if (drainFailed(registry)) AfterDrainError else TimedOut
    s' = { ...s, stage: Done, after: registry, rechecked: true,
      retained: not(exitRecorded(registry)), outcome: outcome },
  }

  action scenario(before: Registry, handle: bool, result: Wait, after: Registry,
      legacy: bool): bool =
    match s.stage {
      | Initial => begin(before, handle, false)
      | Probing => probe(result)
      | Waiting => wait(result, legacy)
      | Rechecking => recheck(after)
      | Done => s' = s
    }

  action knownExitStep = scenario(ExitThenDrainFailed, false, NoSignal, Registered, false)
  action initialErrorStep = scenario(DrainFailed, true, NoSignal, Registered, false)
  action initialErrorSignaledStep = scenario(DrainFailed, true, Signaled, Registered, false)
  action initialErrorProbeFailedStep = scenario(DrainFailed, true, WaitError, Registered, false)
  action initialErrorMissingHandleStep = scenario(DrainFailed, false, NoSignal, Registered, false)
  action missingHandleStep = scenario(Registered, false, NoSignal, Registered, false)
  action failedWaitExitStep = scenario(Registered, true, WaitError, ExitRecorded, false)
  action bothErrorsStep = scenario(Registered, true, WaitError, DrainFailed, false)
  action signaledStep = scenario(Registered, true, Signaled, DrainFailed, false)
  action exitThenErrorStep = scenario(Registered, true, NoSignal, ExitThenDrainFailed, false)
  action finalErrorStep = scenario(Registered, true, NoSignal, DrainFailed, false)
  action timeoutStep = scenario(Registered, true, NoSignal, Registered, false)
  action legacyStep = scenario(Registered, true, WaitError, ExitRecorded, true)
  action legacyInitialStep =
    if (s.stage == Initial) begin(DrainFailed, true, true) else s' = s

  action step = any {
    {
      nondet registry = Set(Registered, ExitRecorded, DrainFailed, ExitThenDrainFailed).oneOf()
      nondet handle = Bool.oneOf()
      begin(registry, handle, false)
    },
    {
      nondet result = Set(NoSignal, Signaled, WaitError).oneOf()
      probe(result)
    },
    {
      nondet result = Set(NoSignal, Signaled, WaitError).oneOf()
      wait(result, false)
    },
    {
      nondet registry = Set(Registered, ExitRecorded, DrainFailed, ExitThenDrainFailed).oneOf()
      recheck(registry)
    },
  }

  val Safety = all {
    s.stage == Done and s.waited implies s.rechecked,
    s.waited implies s.haveHandle,
    s.probed implies s.before == DrainFailed and s.haveHandle and not(s.waited or s.rechecked),
    s.stage == Done and s.before == DrainFailed and s.haveHandle implies s.probed,
    s.probed and s.wait != Signaled implies s.outcome == BeforeDrainError,
    s.retained == not(exitRecorded(s.before) or exitRecorded(s.after)),
    s.stage == Done implies
      (s.outcome == Confirmed) == (not(s.retained) or s.wait == Signaled),
    s.rechecked and s.retained and s.wait == WaitError implies s.outcome == WaitFailed,
  }
}
