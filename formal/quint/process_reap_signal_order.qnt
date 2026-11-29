module ProcessReapSignalOrderSpec {
  const REAP_OUTSIDE_GUARD: bool
  type Result = Unpolled | Pending | Retryable | Reaped | Unwaitable
  type Stage = Idle | Verified | Finished
  type State = { stage: Stage, waitResult: Result, released: bool, staleSend: bool }
  var s: State

  action init = s' = { stage: Idle, waitResult: Unpolled, released: false, staleSend: false }

  action verify = all {
    s.stage == Idle,
    not(s.released),
    s' = { ...s, stage: Verified },
  }
  action send = all {
    s.stage == Verified,
    s' = { ...s, stage: Finished, staleSend: s.released },
  }
  action pollResult(result: Result): bool = all {
    s.stage != Verified or REAP_OUTSIDE_GUARD,
    s.waitResult.in(Set(Unpolled, Pending, Retryable)),
    s' = { ...s, waitResult: result, released: result.in(Set(Reaped, Unwaitable)) },
  }
  action step = any {
    verify, send,
    pollResult(Pending), pollResult(Retryable), pollResult(Reaped), pollResult(Unwaitable),
  }

  action pendingStep = if (s.waitResult == Unpolled) pollResult(Pending) else s' = s
  action retryableStep = if (s.waitResult == Unpolled) pollResult(Retryable) else s' = s
  action reapedStep = if (s.waitResult == Unpolled) pollResult(Reaped) else s' = s
  action unwaitableStep = if (s.waitResult == Unpolled) pollResult(Unwaitable) else s' = s
  action signalThenReapStep =
    if (s.stage == Idle) verify
    else if (s.stage == Verified) send
    else if (s.waitResult == Unpolled) pollResult(Reaped)
    else s' = s

  val Safety = all {
    not(s.staleSend),
    s.waitResult.in(Set(Reaped, Unwaitable)) implies s.released,
  }
}

module ProcessReapSignalOrder {
  import ProcessReapSignalOrderSpec(REAP_OUTSIDE_GUARD=false).*
}
module ProcessReapSignalOrderUnguarded {
  import ProcessReapSignalOrderSpec(REAP_OUTSIDE_GUARD=true).*
}
