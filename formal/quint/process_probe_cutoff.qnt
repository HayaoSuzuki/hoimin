module ProcessProbeCutoffSpec {
  const ALLOW_LATE_PROBE: bool
  type Stage = Initial | Ready | Queued | Running | Returned | Disposing | Settled
  type Reply = Absent | Present | Failed
  type Verdict = Pending | Quiescent | Unproven | Error
  type State = { stage: Stage, now: int, reply: Reply, startedAt: int, acceptedAt: int,
    verdict: Verdict, observed: Stage, canClose: bool }
  var s: State

  pure val cutoff = 2

  action init = s' = { stage: Initial, now: 0, reply: Absent, startedAt: -1, acceptedAt: -1,
    verdict: Pending, observed: Initial, canClose: false }

  action request(reply: Reply): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Ready, reply: reply },
  }
  action tick = all {
    Set(Ready, Queued, Running, Returned).contains(s.stage),
    s.now < cutoff,
    s' = { ...s, now: s.now + 1 },
  }
  action submit = all {
    s.stage == Ready,
    s' = if (s.now < cutoff) { ...s, stage: Queued }
      else { ...s, stage: Settled, verdict: Unproven },
  }
  action pickup = all {
    s.stage == Queued,
    s' = if (s.now < cutoff or ALLOW_LATE_PROBE) { ...s, stage: Running, startedAt: s.now }
      else { ...s, stage: Disposing },
  }
  action complete = all {
    s.stage == Running,
    s' = { ...s, stage: if (s.verdict == Pending) Returned else Disposing },
  }

  pure def verdict(reply: Reply): Verdict =
    if (reply == Absent) Quiescent else if (reply == Failed) Error else Unproven

  action accept = all {
    s.stage == Returned,
    s.now < cutoff,
    s.verdict == Pending,
    s' = { ...s, stage: Disposing, verdict: verdict(s.reply), acceptedAt: s.now },
  }
  action expire = all {
    Set(Queued, Running, Returned, Disposing, Settled).contains(s.stage),
    s.verdict == Pending,
    s.now >= cutoff,
    s' = { ...s, verdict: Unproven, stage: if (s.stage == Returned) Disposing else s.stage },
  }
  action dispose = all { s.stage == Disposing, s' = { ...s, stage: Settled } }
  action inspect = all {
    s.verdict != Pending,
    s.stage != s.observed,
    s' = { ...s, observed: s.stage, canClose: s.stage == Settled },
  }

  action step = any {
    request(Absent), request(Present), request(Failed), tick, submit, pickup,
    complete, accept, expire, dispose, inspect,
  }

  action funded(reply: Reply): bool = match s.stage {
    | Initial => request(reply)
    | Ready => submit
    | Queued => pickup
    | Running => complete
    | Returned => accept
    | Disposing => dispose
    | Settled => inspect
  }
  action absenceStep = funded(Absent)
  action presentStep = funded(Present)
  action fundedErrorStep = funded(Failed)

  action expiryWithOwner(startEarly: bool): bool =
    if (s.stage == Initial) request(Absent)
    else if (s.stage == Ready) submit
    else if (startEarly and s.stage == Queued) pickup
    else if (s.now < cutoff) tick
    else if (s.verdict == Pending) expire
    else if (s.observed != s.stage) inspect
    else if (s.stage == Queued) pickup
    else if (s.stage == Running) complete
    else dispose

  action expiredQueueStep = expiryWithOwner(false)
  action expiredRunningStep = expiryWithOwner(true)
  action forgetRunningOwnerStep =
    if (s.stage == Running and s.verdict == Unproven)
      s' = { ...s, observed: Running, canClose: true }
    else expiredRunningStep
  action expiredReplyStep =
    if (Set(Initial, Ready, Queued, Running).contains(s.stage)) funded(Failed)
    else if (s.stage == Returned and s.now < cutoff) tick
    else if (s.verdict == Pending) expire
    else if (s.stage != s.observed) inspect
    else dispose

  action expiredRetryStep =
    if (s.stage == Initial) request(Absent)
    else if (s.stage == Ready and s.now < cutoff) tick
    else if (s.stage == Ready) submit
    else inspect

  val Safety = all {
    s.startedAt < cutoff,
    s.acceptedAt >= 0 implies (s.startedAt >= 0 and s.acceptedAt < cutoff),
    s.verdict == Quiescent implies (s.acceptedAt >= 0 and s.reply == Absent),
    s.verdict == Error implies (s.acceptedAt >= 0 and s.reply == Failed),
    s.canClose == (s.observed == Settled),
    s.canClose implies s.stage == Settled,
  }
}

module ProcessProbeCutoff { import ProcessProbeCutoffSpec(ALLOW_LATE_PROBE=false).* }
module ProcessProbeIgnoresQueueExpiry { import ProcessProbeCutoffSpec(ALLOW_LATE_PROBE=true).* }
