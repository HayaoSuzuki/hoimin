module ProcessUnattachedReapSpec {
  const SKIP_WAIT_AFTER_SIGNAL_ERROR: bool
  type Stage = Initial | Signalling | Waiting | Disposing | Finished
  type Wait = Reaped | WaitFailed | Expired
  type Error = Attachment | SignalFailure | WaitFailure | WaitTimeout | DisposalFailure
  type Input = { signalFailed: bool, wait: Wait, disposalFailed: bool }
  type State = { stage: Stage, input: Input, waited: bool, rootReaped: bool, allReaped: bool,
    errors: List[Error] }
  var s: State

  pure val ready = { signalFailed: false, wait: Reaped, disposalFailed: false }
  action init = s' = { stage: Initial, input: ready, waited: false, rootReaped: false,
    allReaped: false, errors: [] }

  action attachFailure(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Signalling, input: input, errors: [Attachment] },
  }
  action signal = all {
    s.stage == Signalling,
    s' = { ...s,
      stage: if (s.input.signalFailed and SKIP_WAIT_AFTER_SIGNAL_ERROR) Disposing else Waiting,
      errors: if (s.input.signalFailed) s.errors.append(SignalFailure) else s.errors,
    },
  }
  action wait = all {
    s.stage == Waiting,
    s' = { ...s, stage: Disposing, waited: true, rootReaped: s.input.wait == Reaped,
      errors: match s.input.wait {
        | Reaped => s.errors
        | WaitFailed => s.errors.append(WaitFailure)
        | Expired => s.errors.append(WaitTimeout)
      },
    },
  }
  action dispose = all {
    s.stage == Disposing,
    s' = { ...s, stage: Finished, allReaped: s.rootReaped and not(s.input.disposalFailed),
      errors: if (s.input.disposalFailed) s.errors.append(DisposalFailure) else s.errors,
    },
  }

  action scenario(input: Input): bool = match s.stage {
    | Initial => attachFailure(input)
    | Signalling => signal
    | Waiting => wait
    | Disposing => dispose
    | Finished => all { s.stage == Initial, s' = s }
  }
  action reapedStep = scenario(ready)
  action failedSignalReapedStep = scenario({ ...ready, signalFailed: true })
  action failedSignalWaitErrorStep =
    scenario({ ...ready, signalFailed: true, wait: WaitFailed })
  action failedSignalTimeoutStep = scenario({ ...ready, signalFailed: true, wait: Expired })
  action disposalFailureStep = scenario({ ...ready, disposalFailed: true })
  action step = {
    nondet signalFailed = Bool.oneOf()
    nondet reply = Set(Reaped, WaitFailed, Expired).oneOf()
    nondet disposalFailed = Bool.oneOf()
    scenario({ signalFailed: signalFailed, wait: reply, disposalFailed: disposalFailed })
  }

  val Safety = all {
    s.stage != Initial implies s.errors.head() == Attachment,
    s.rootReaped implies (s.waited and s.input.wait == Reaped),
    s.stage == Finished implies all {
      s.waited,
      s.allReaped == (s.input.wait == Reaped and not(s.input.disposalFailed)),
      s.errors == List(
        [Attachment],
        if (s.input.signalFailed) [SignalFailure] else [],
        if (s.input.wait == WaitFailed) [WaitFailure] else if (s.input.wait == Expired) [WaitTimeout] else [],
        if (s.input.disposalFailed) [DisposalFailure] else [],
      ).foldl([], (ordered, group) => ordered.concat(group)),
    },
  }
}

module ProcessUnattachedReap {
  import ProcessUnattachedReapSpec(SKIP_WAIT_AFTER_SIGNAL_ERROR=false).*
}
module ProcessUnattachedSkipsWait {
  import ProcessUnattachedReapSpec(SKIP_WAIT_AFTER_SIGNAL_ERROR=true).*
}
