module ProcessReapedRetrySpec {
  const DISCARD_RETRY_EVIDENCE: bool
  type Stage = Initial | Retrying | Probing | Finished
  type Retry = Cleared | Unsettled | RetryFailed
  type Probe = Absent | Present | ProbeFailed
  type Diagnostic = NoError | ClassificationError | TerminationError
  type Input = { classifyFailed: bool, retry: Retry, probe: Probe }
  type State = { stage: Stage, input: Input, primary: Diagnostic, retryFailed: bool,
    probed: bool, probeFailed: bool, reaped: bool }
  var s: State

  pure val verified = { classifyFailed: false, retry: Cleared, probe: Present }
  action init = s' = { stage: Initial, input: verified, primary: NoError, retryFailed: false,
    probed: false, probeFailed: false, reaped: false }
  action firstFailure(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Retrying, input: input,
      primary: if (input.classifyFailed) ClassificationError else TerminationError },
  }
  action retry = all {
    s.stage == Retrying,
    s' = if (s.input.retry == Cleared) { ...s, stage: Finished, reaped: not(DISCARD_RETRY_EVIDENCE) }
      else { ...s, stage: Probing, retryFailed: s.input.retry == RetryFailed },
  }
  action observe = all {
    s.stage == Probing,
    s' = { ...s, stage: Finished, probed: true, probeFailed: s.input.probe == ProbeFailed,
      reaped: s.input.probe == Absent },
  }
  action scenario(input: Input): bool = match s.stage {
    | Initial => firstFailure(input)
    | Retrying => retry
    | Probing => observe
    | Finished => all { s.stage == Initial, s' = s }
  }

  action retryClearedStep = scenario(verified)
  action evidenceAfterRetryErrorStep = scenario({ ...verified, retry: RetryFailed, probe: Absent })
  action stillPresentStep = scenario({ ...verified, retry: Unsettled })
  action bothFailuresStep = scenario({ ...verified, classifyFailed: true, retry: RetryFailed })
  action probeFailedStep = scenario({ ...verified, retry: Unsettled, probe: ProbeFailed })
  action step = {
    nondet classifyFailed = Bool.oneOf()
    nondet retry = Set(Cleared, Unsettled, RetryFailed).oneOf()
    nondet probe = Set(Absent, Present, ProbeFailed).oneOf()
    scenario({ classifyFailed: classifyFailed, retry: retry, probe: probe })
  }

  val Safety = all {
    s.stage != Initial implies s.primary ==
      (if (s.input.classifyFailed) ClassificationError else TerminationError),
    s.stage == Finished implies all {
      s.retryFailed == (s.input.retry == RetryFailed),
      s.probed == (s.input.retry != Cleared),
      s.probeFailed == (s.probed and s.input.probe == ProbeFailed),
      s.reaped == (s.input.retry == Cleared or (s.probed and s.input.probe == Absent)),
    },
  }
}

module ProcessReapedRetry { import ProcessReapedRetrySpec(DISCARD_RETRY_EVIDENCE=false).* }
module ProcessReapedRetryLosesEvidence {
  import ProcessReapedRetrySpec(DISCARD_RETRY_EVIDENCE=true).*
}
