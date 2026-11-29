module ProcessSpoolFailure {
  type Error = NoError | SpoolError | AdmissionRefused | PipeError | JoinError | CloseTimeout
  type Stage = Initial | Draining | Joined
  type Input = { observed: Error, drain: Error, collectorJoined: bool }
  type State = { stage: Stage, input: Input, recorded: Error, diagnostics: List[Error],
    quiescent: bool, degraded: bool }
  var s: State

  pure val empty = { observed: NoError, drain: NoError, collectorJoined: true }
  action init = s' = {
    stage: Initial, input: empty, recorded: NoError, diagnostics: [],
    quiescent: false, degraded: false,
  }

  action observe(input: Input, legacy: bool): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Draining, input: input,
      recorded: if (legacy) NoError else input.observed },
  }

  pure def mergeErrors(recorded: Error, drain: Error): List[Error] =
    if (recorded == NoError) (if (drain == NoError) [] else [drain])
    else if (drain == NoError or drain == recorded) [recorded]
    else if (recorded == AdmissionRefused or drain == CloseTimeout) [recorded, drain]
    else [drain, recorded]

  action join = all {
    s.stage == Draining,
    val diagnostics = mergeErrors(s.recorded, s.input.drain)
    s' = { ...s, stage: Joined, diagnostics: diagnostics, quiescent: s.input.collectorJoined,
      degraded: diagnostics == [CloseTimeout] },
  }

  action scenario(input: Input, legacy: bool): bool =
    match s.stage {
      | Initial => observe(input, legacy)
      | Draining => join
      | Joined => s' = s
    }

  action expiredCollectorStep = scenario({ observed: SpoolError, drain: CloseTimeout, collectorJoined: false }, false)
  action priorPipeErrorStep = scenario({ ...empty, observed: SpoolError, drain: PipeError }, false)
  action priorJoinErrorStep = scenario({ ...empty, observed: SpoolError, drain: JoinError }, false)
  action duplicateCollectorErrorStep = scenario({ ...empty, observed: SpoolError, drain: SpoolError }, false)
  action ordinaryTimeoutStep = scenario({ ...empty, drain: CloseTimeout }, false)
  action refusedAdmissionStep = scenario({ ...empty, observed: AdmissionRefused, drain: PipeError }, false)
  action legacyStep = scenario({ observed: SpoolError, drain: CloseTimeout, collectorJoined: false }, true)

  action step = any {
    {
      nondet observed = Set(NoError, SpoolError, AdmissionRefused).oneOf()
      nondet drain = Set(NoError, SpoolError, PipeError, JoinError, CloseTimeout, AdmissionRefused).oneOf()
      nondet collectorJoined = Bool.oneOf()
      observe({ observed: observed, drain: drain, collectorJoined: collectorJoined }, false)
    },
    join,
  }

  val Safety = all {
    s.stage == Joined implies s.quiescent == s.input.collectorJoined,
    s.stage == Joined and s.input.observed != NoError implies all {
      not(s.degraded),
      s.diagnostics.select(error => error == s.input.observed).length() == 1,
    },
    s.stage == Joined and s.input.observed == SpoolError and s.input.drain == CloseTimeout implies
      s.diagnostics == [SpoolError, CloseTimeout],
  }
}
