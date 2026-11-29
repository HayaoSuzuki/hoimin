module ProcessOutputAdmission {
  type Error = NoError | OwnedLimit | Reserve | PipeError | CloseTimeout | ProcessError
  type Stage = Initial | Draining | Finished
  type Input = { refusal: Error, pipeFailed: bool, collectorTimedOut: bool, processFailed: bool }
  type State = { stage: Stage, input: Input, published: Error, cancelled: bool,
    quiescent: bool, degraded: bool, diagnostics: List[Error] }
  var s: State

  pure val ordinary = { refusal: NoError, pipeFailed: false, collectorTimedOut: false, processFailed: false }
  action init = s' = { stage: Initial, input: ordinary, published: NoError, cancelled: false,
    quiescent: false, degraded: false, diagnostics: [] }

  action record(input: Input, losesRefusal: bool): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Draining, input: input, cancelled: input.refusal != NoError,
      published: if (losesRefusal) NoError else input.refusal },
  }

  pure def drainError(input: Input): Error =
    if (input.pipeFailed) PipeError
    else if (input.collectorTimedOut) CloseTimeout
    else input.refusal

  pure def lastDiagnostic(errors: List[Error]): Error =
    if (errors.length() == 0) NoError else errors.nth(errors.length() - 1)

  pure def diagnostics(input: Input, published: Error): List[Error] = {
    val drain = drainError(input)
    val refusal = if (published == NoError and drain.in(Set(OwnedLimit, Reserve))) drain else published
    if (refusal != NoError) {
      [refusal].concat(if (drain == NoError or drain == refusal) [] else [drain])
        .concat(if (input.processFailed) [ProcessError] else [])
    }
    else if (input.processFailed) [ProcessError]
    else if (drain == PipeError) [PipeError] else []
  }

  action finish = all {
    s.stage == Draining,
    val errors = diagnostics(s.input, s.published)
    s' = { ...s, stage: Finished, quiescent: not(s.input.collectorTimedOut),
      diagnostics: errors, degraded: errors.length() == 0 and drainError(s.input) == CloseTimeout },
  }

  action scenario(input: Input, losesRefusal: bool): bool =
    match s.stage {
      | Initial => record(input, losesRefusal)
      | Draining => finish
      | Finished => s' = s
    }

  action lostAtCutoffStep = scenario({ ...ordinary, refusal: OwnedLimit, collectorTimedOut: true }, false)
  action lostToPipeStep = scenario({ ...ordinary, refusal: Reserve, pipeFailed: true }, false)
  action simultaneousStep = scenario({ ...ordinary, refusal: OwnedLimit, pipeFailed: true,
    collectorTimedOut: true, processFailed: true }, false)
  action duplicateStep = scenario({ ...ordinary, refusal: Reserve, processFailed: true }, false)
  action ordinaryTimeoutStep = scenario({ ...ordinary, collectorTimedOut: true }, false)
  action ordinaryErrorsStep = scenario({ ...ordinary, pipeFailed: true, processFailed: true }, false)
  action legacyStep = scenario({ ...ordinary, refusal: OwnedLimit, collectorTimedOut: true }, true)

  action step = any {
    {
      nondet refusal = Set(NoError, OwnedLimit, Reserve).oneOf()
      nondet pipeFailed = Bool.oneOf()
      nondet collectorTimedOut = Bool.oneOf()
      nondet processFailed = Bool.oneOf()
      record({ refusal: refusal, pipeFailed: pipeFailed, collectorTimedOut: collectorTimedOut,
        processFailed: processFailed }, false)
    },
    finish,
  }

  val Safety = all {
    s.stage == Finished and s.input.refusal != NoError implies all {
      if (s.diagnostics.length() == 0) false else s.diagnostics.nth(0) == s.input.refusal,
      s.diagnostics.select(err => err == s.input.refusal).length() == 1,
      not(s.degraded),
    },
    s.stage == Finished implies s.quiescent == not(s.input.collectorTimedOut),
    s.stage == Finished and s.input.refusal != NoError and s.input.processFailed implies
      lastDiagnostic(s.diagnostics) == ProcessError,
  }
}
