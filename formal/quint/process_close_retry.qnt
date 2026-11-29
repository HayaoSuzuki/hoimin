module ProcessCloseRetrySpec {
  const FORGET_RUNNING_CLOSE: bool
  type Stage = Idle | Running | FirstWaitExpired | RetryWaitExpired | Released | Finished
  type State = { stage: Stage, running: int, attempts: int }
  var s: State

  action init = s' = { stage: Idle, running: 0, attempts: 0 }
  action step = match s.stage {
    | Idle => s' = { stage: Running, running: 1, attempts: 1 }
    | Running => s' = { ...s, stage: FirstWaitExpired }
    | FirstWaitExpired => {
      val duplicate = if (FORGET_RUNNING_CLOSE) 1 else 0
      s' = { stage: RetryWaitExpired, running: s.running + duplicate, attempts: s.attempts + duplicate }
    }
    | RetryWaitExpired => s' = { ...s, stage: Released, running: 0 }
    | Released => s' = { ...s, stage: Finished, attempts: s.attempts + 1 }
    | Finished => all { s.stage == Idle, s' = s }
  }

  val Safety = all {
    s.running <= 1,
    (s.stage == FirstWaitExpired or s.stage == RetryWaitExpired) implies (s.running == 1 and s.attempts == 1),
  }
}

module ProcessCloseRetry { import ProcessCloseRetrySpec(FORGET_RUNNING_CLOSE=false).* }
module ProcessCloseForgetsRunningAttempt { import ProcessCloseRetrySpec(FORGET_RUNNING_CLOSE=true).* }
