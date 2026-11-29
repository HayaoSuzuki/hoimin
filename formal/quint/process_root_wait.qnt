module ProcessRootWaitSpec {
  const LOSE_REAP_AFTER_KILL_ERROR: bool
  type Stage = Initial | FirstWait | KillRoot | SecondWait | Finished
  type Reply = Reaped | WaitFailed | Expired
  type Result = Pending | Succeeded | WaitError | KillError | TimeoutError
  type Input = { first: Reply, killFailed: bool, second: Reply }
  type State = { stage: Stage, input: Input, retried: bool, reaped: bool, result: Result }
  var s: State

  pure val ready = { first: Reaped, killFailed: false, second: Reaped }
  action init = s' = { stage: Initial, input: ready, retried: false, reaped: false, result: Pending }

  action start(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: FirstWait, input: input },
  }
  action first = all {
    s.stage == FirstWait,
    s' = match s.input.first {
      | Reaped => { ...s, stage: Finished, reaped: true, result: Succeeded }
      | WaitFailed => { ...s, stage: Finished, result: WaitError }
      | Expired => { ...s, stage: KillRoot }
    },
  }
  action signal = all {
    s.stage == KillRoot,
    s' = { ...s, stage: SecondWait, retried: true },
  }
  action second = all {
    s.stage == SecondWait,
    val result = if (s.input.killFailed) KillError else match s.input.second {
      | Reaped => Succeeded
      | WaitFailed => WaitError
      | Expired => TimeoutError
    }
    s' = { ...s, stage: Finished, result: result, reaped:
      s.input.second == Reaped and not(LOSE_REAP_AFTER_KILL_ERROR and s.input.killFailed) },
  }

  action scenario(input: Input): bool = match s.stage {
    | Initial => start(input)
    | FirstWait => first
    | KillRoot => signal
    | SecondWait => second
    | Finished => all { s.stage == Initial, s' = s }
  }

  action firstReapedStep = scenario(ready)
  action firstFailedStep = scenario({ ...ready, first: WaitFailed })
  action failedKillThenReapedStep = scenario({ ...ready, first: Expired, killFailed: true })
  action failedKillThenWaitErrorStep =
    scenario({ ...ready, first: Expired, killFailed: true, second: WaitFailed })
  action secondExpiredStep = scenario({ ...ready, first: Expired, second: Expired })

  action step = {
    nondet first = Set(Reaped, WaitFailed, Expired).oneOf()
    nondet killFailed = Bool.oneOf()
    nondet second = Set(Reaped, WaitFailed, Expired).oneOf()
    scenario({ first: first, killFailed: killFailed, second: second })
  }

  val Safety = all {
    s.retried implies s.input.first == Expired,
    s.stage == Finished implies (s.reaped ==
      (s.input.first == Reaped or (s.retried and s.input.second == Reaped))),
    (s.stage == Finished and s.retried and s.input.killFailed) implies s.result == KillError,
  }
}

module ProcessRootWait { import ProcessRootWaitSpec(LOSE_REAP_AFTER_KILL_ERROR=false).* }
module ProcessRootWaitLosesReap { import ProcessRootWaitSpec(LOSE_REAP_AFTER_KILL_ERROR=true).* }
