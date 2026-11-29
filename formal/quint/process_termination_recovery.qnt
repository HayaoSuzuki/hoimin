module ProcessTerminationRecoverySpec {
  const DISCARD_PROOF_WITH_ERROR: bool
  type Stage = Initial | FailedSignal | Reaping | Probing | Disposing | Finished
  type Probe = Gone | Unknown | ProbeFailed
  type Input = { rootReaped: bool, probe: Probe, disposed: bool }
  type State = { stage: Stage, input: Input, primaryFailure: bool,
    probed: bool, absenceObserved: bool, allReaped: bool }
  var s: State

  pure val verified = { rootReaped: true, probe: Gone, disposed: true }
  action init = s' = { stage: Initial, input: verified, primaryFailure: false,
    probed: false, absenceObserved: false, allReaped: false }

  action failSignal(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: FailedSignal, input: input, primaryFailure: true },
  }
  action retry = all { s.stage == FailedSignal, s' = { ...s, stage: Reaping } }
  action reap = all {
    s.stage == Reaping,
    s' = { ...s, stage: if (s.input.rootReaped) Probing else Disposing },
  }
  action probe = all {
    s.stage == Probing,
    s' = { ...s, stage: Disposing, probed: true, absenceObserved: s.input.probe == Gone },
  }
  action dispose = all {
    s.stage == Disposing,
    s' = { ...s, stage: Finished, allReaped:
      s.absenceObserved and s.input.disposed and not(DISCARD_PROOF_WITH_ERROR) },
  }

  action scenario(input: Input): bool = match s.stage {
    | Initial => failSignal(input)
    | FailedSignal => retry
    | Reaping => reap
    | Probing => probe
    | Disposing => dispose
    | Finished => all { s.stage == Initial, s' = s }
  }
  action verifiedStep = scenario(verified)
  action rootFailedStep = scenario({ ...verified, rootReaped: false })
  action groupPresentStep = scenario({ ...verified, probe: Unknown })
  action probeFailedStep = scenario({ ...verified, probe: ProbeFailed })
  action disposalFailedStep = scenario({ ...verified, disposed: false })

  action step = {
    nondet rootReaped = Bool.oneOf()
    nondet reply = Set(Gone, Unknown, ProbeFailed).oneOf()
    nondet disposed = Bool.oneOf()
    scenario({ rootReaped: rootReaped, probe: reply, disposed: disposed })
  }

  val Safety = all {
    s.stage != Initial implies s.primaryFailure,
    s.probed implies s.input.rootReaped,
    s.allReaped implies (s.stage == Finished and s.probed and s.input.probe == Gone and s.input.disposed),
    s.stage == Finished implies (s.allReaped ==
      (s.input.rootReaped and s.input.probe == Gone and s.input.disposed)),
  }
}

module ProcessTerminationRecovery {
  import ProcessTerminationRecoverySpec(DISCARD_PROOF_WITH_ERROR=false).*
}
module ProcessTerminationDiscardsRecoveryProof {
  import ProcessTerminationRecoverySpec(DISCARD_PROOF_WITH_ERROR=true).*
}
