module DiskMonitorJoinSpec {
  const REFUSE_PENDING_RETRY: bool
  type Phase = Initial | Joining | FirstExpired | Retrying | Finished
  type Join = Pending | Joined | Failed
  type Result = Waiting | Confirmed | Unjoined
  type State = { phase: Phase, evidence: Join, retryExpired: bool, retry: Result, joinAttempts: int }
  var s: State

  action init = s' = { phase: Initial, evidence: Pending, retryExpired: false, retry: Waiting, joinAttempts: 0 }
  action start = all { s.phase == Initial, s' = { ...s, phase: Joining, joinAttempts: 1 } }
  action firstTimeout = all { s.phase == Joining, s' = { ...s, phase: FirstExpired } }
  action retry = all {
    s.phase == FirstExpired,
    s' = if (REFUSE_PENDING_RETRY) { ...s, phase: Finished, retry: Unjoined }
      else { ...s, phase: Retrying },
  }
  action observe(evidence: Join, expired: bool): bool = all {
    s.phase == Retrying,
    s' = { ...s, phase: Finished, evidence: evidence, retryExpired: expired,
      retry: if (evidence == Joined) Confirmed else Unjoined },
  }

  action step = any { start, firstTimeout, retry, observe(Joined, false), observe(Failed, false), observe(Pending, true) }

  action scenario(evidence: Join, expired: bool): bool = match s.phase {
    | Initial => start
    | Joining => firstTimeout
    | FirstExpired => retry
    | _ => observe(evidence, expired)
  }

  action retryJoinedStep = scenario(Joined, false)
  action retryFailedStep = scenario(Failed, false)
  action retryExpiredStep = scenario(Pending, true)

  val Safety = all {
    s.joinAttempts <= 1,
    (s.retry == Confirmed) implies s.evidence == Joined,
    (s.retry == Unjoined) implies (s.evidence == Failed or s.retryExpired),
  }
}

module DiskMonitorJoin { import DiskMonitorJoinSpec(REFUSE_PENDING_RETRY=false).* }
module DiskMonitorRefusesPendingRetry { import DiskMonitorJoinSpec(REFUSE_PENDING_RETRY=true).* }
