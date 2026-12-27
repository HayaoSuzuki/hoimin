// Both creates have completed. The two test requests are paused at
// run_owned entry. Dispatch stops here. The two handles stay distinct.
module environment_supervisor {
  type Target = Held | Cancelled | Detached | Returned
  type Phase = Working | Sealed | Sampled | Retry | Submitted | Reported
  type Event = Init | Cancel | Detach | Peer | Return | Release | Seal | Read
    | Funded | Expired | ReapLoss | OutputLoss | Success | Cutoff
  type State = {
    index: int, event: Event, target: Target, peer: bool,
    requests: int, owner: bool, active: int,
    phase: Phase, sample: int, reports: int,
    reapLost: bool, outputLost: bool, reaped: bool, joined: bool,
    starts: int -> int
  }
  var s: State

  pure val workers = Set(0, 1)
  action init = s' = {
    index: 0, event: Init, target: Held, peer: true,
    requests: 2, owner: false, active: 2,
    phase: Working, sample: 0, reports: 0,
    reapLost: false, outputLost: false, reaped: false, joined: false,
    starts: workers.mapBy(_ => 0)
  }

  action record(e: Event, t: State): bool = s' = { ...t, event: e, index: s.index + 1 }
  action cancel = all { s.target == Held, record(Cancel, { ...s, target: Cancelled }) }
  action detach = all { s.target == Cancelled, record(Detach, { ...s, target: Detached }) }
  action peer = all {
    s.target != Held, s.peer,
    record(Peer, { ...s, peer: false, requests: s.requests - 1, active: s.active - 1 })
  }
  // A prepared supervisor adds one registration. Returning the error
  // releases the request guard in the same poll. The net change is zero.
  action returned = all {
    s.target == Detached,
    record(Return, { ...s, target: Returned, requests: s.requests - 1, owner: true })
  }
  action release = all {
    s.owner, record(Release, { ...s, owner: false, active: s.active - 1 })
  }
  action lose(reap: bool): bool = all {
    s.requests == 0, s.phase == Working, not(if (reap) s.reapLost else s.outputLost),
    record(if (reap) ReapLoss else OutputLoss,
      { ...s, reapLost: s.reapLost or reap, outputLost: s.outputLost or not(reap) })
  }

  // shutdown closes the registry before acquiring shutdown_owner.
  action seal = all {
    s.requests == 0, s.phase == Working, record(Seal, { ...s, phase: Sealed })
  }
  // A fresh call or another iteration of the same funded call.
  action read = all {
    s.requests == 0, s.reports < 3, Set(Sealed, Retry, Reported).contains(s.phase),
    record(Read, { ...s, phase: Sampled, sample: s.active, reaped: false, joined: false })
  }
  pure def decide(x: State, count: int, funded: bool): State = {
    val quiet = count == 0
    val reap = quiet and not(x.reapLost)
    val output = quiet and not(x.outputLost)
    val submit = funded and reap and output and x.starts.get(0) == 0
    val phase = if (submit) Submitted else if (funded and not(quiet)) Retry else Reported
    { ...x, phase: phase, reaped: reap, joined: output,
      active: x.active + (if (submit) workers.size() else 0),
      reports: x.reports + (if (phase == Reported) 1 else 0) }
  }
  action judge(funded: bool): bool = all {
    s.phase == Sampled, record(if (funded) Funded else Expired, decide(s, s.sample, funded))
  }
  // Hold both cleanup tasks before spawn. Either both commands return
  // complete receipts or the deadline passes before either can start.
  // At cutoff finish_shutdown already sampled both registrations.
  action finish(ok: bool): bool = all {
    s.phase == Submitted,
    record(if (ok) Success else Cutoff, { ...s, phase: Reported, reports: s.reports + 1,
      active: s.active - workers.size(), reaped: ok, joined: ok,
      starts: if (ok) workers.mapBy(i => s.starts.get(i) + 1) else s.starts })
  }

  action step = any {
    cancel, detach, peer, returned, release, lose(true), lose(false),
    seal, read, judge(true), judge(false), finish(true), finish(false)
  }

  val sealedLive = s.phase == Sealed and s.owner
  val pending = s.phase == Sampled and s.sample == 1
  val stale = pending and not(s.owner)
  val retried = s.phase == Retry and not(s.owner)
  val expiredBusy = s.event == Expired and s.sample == 1
  val expiredQuiet = s.event == Expired and s.sample == 0
  val blocked = s.event == Funded and s.phase == Reported and (s.reapLost or s.outputLost)
  val repeated = s.reports >= 2 and s.event == Funded and s.starts.get(0) == 1
  val cutoff = s.event == Cutoff
  val Safety = all {
    s.requests == (if (s.peer) 1 else 0) + (if (s.target == Returned) 0 else 1),
    s.active == s.requests + (if (s.owner) 1 else 0) + (if (s.phase == Submitted) 2 else 0),
    s.owner implies s.target == Returned,
    s.phase != Working implies s.requests == 0,
    s.phase == Submitted implies (s.sample == 0 and s.event == Funded and
      not(s.owner or s.reapLost or s.outputLost) and s.reaped and s.joined),
    s.phase == Retry implies (s.sample > 0 and not(s.reaped or s.joined)),
    Set(Funded, Expired).contains(s.event) implies all {
      s.reaped == (s.sample == 0 and not(s.reapLost)),
      s.joined == (s.sample == 0 and not(s.outputLost)),
      (s.phase == Retry) iff (s.sample > 0 and s.event == Funded),
      (s.phase == Submitted) iff
        (s.event == Funded and s.reaped and s.joined and s.starts.get(0) == 0)
    },
    workers.forall(i => all {
      s.starts.get(i) >= 0, s.starts.get(i) <= 1,
      s.starts.get(i) == s.starts.get(0),
      s.starts.get(i) > 0 implies (not(s.owner or s.reapLost or s.outputLost) and s.requests == 0),
      s.event == Success implies s.starts.get(i) == 1,
      (s.event == Cutoff or s.phase == Submitted) implies s.starts.get(i) == 0
    })
  }

  action schedule(plan: List[Event]): bool = {
    val e = if (s.index < plan.length()) plan.nth(s.index) else Init
    match e {
      | Init => all { false, s' = s }
      | Cancel => cancel
      | Detach => detach
      | Peer => peer
      | Return => returned
      | Release => release
      | Seal => seal
      | Read => read
      | ReapLoss => lose(true)
      | OutputLoss => lose(false)
      | Funded => judge(true)
      | Expired => judge(false)
      | Success => finish(true)
      | Cutoff => finish(false)
    }
  }

  pure val detachFirst = [Cancel, Detach, Return, Peer]
  pure val peerFirst = [Cancel, Peer, Detach, Return]
  pure val overlap = [Cancel, Detach, Peer, Return]
  pure val retry = [Read, Funded, Success, Read, Funded]
  pure val early = [Seal, Release, Read, Funded, Success, Read, Funded, Read, Funded]
  pure val late = [Seal, Read, Release, Funded].concat(retry).concat([Read, Funded])
  pure val earlyExpired = [Seal, Release, Read, Expired].concat(retry)
  pure val lateExpired = [Seal, Read, Release, Expired].concat(retry)
  action earlyStep = schedule(detachFirst.concat(early))
  action lateStep = schedule(detachFirst.concat(late))
  action earlyExpiredStep = schedule(detachFirst.concat(earlyExpired))
  action lateExpiredStep = schedule(detachFirst.concat(lateExpired))
  action peerEarlyStep = schedule(peerFirst.concat(early))
  action peerLateStep = schedule(peerFirst.concat(late))
  action peerEarlyExpiredStep = schedule(peerFirst.concat(earlyExpired))
  action peerLateExpiredStep = schedule(peerFirst.concat(lateExpired))
  action heldStep = schedule(overlap.concat([Seal, Read, Funded, Read, Expired, Release]).concat(retry))
  // Release after deciding to retry, or keep the registration across
  // an expired call and release only during the second call.
  action retryReleaseStep = schedule(detachFirst.concat(
    [Seal, Read, Funded, Release]).concat(retry).concat([Read, Funded]))
  action retryExpiredStep = schedule(peerFirst.concat([Seal, Read, Funded, Release, Read, Expired]).concat(retry))
  action reenterStep = schedule(overlap.concat(
    [Seal, Read, Expired, Read, Funded, Read, Release, Expired, Read, Funded, Success]))
  action cutoffStep = schedule(overlap.concat([Seal, Read, Release, Funded, Read, Funded, Cutoff]).concat(retry))
  pure val loss = [Seal, Read, Release, Funded, Read, Funded, Read, Funded, Read, Expired]
  action reapStep = schedule(detachFirst.concat([ReapLoss]).concat(loss))
  action outputStep = schedule(peerFirst.concat([OutputLoss]).concat(loss))
  action bothStep = schedule(overlap.concat([ReapLoss, OutputLoss]).concat(loss))

  // Negative control. The request count is zero while the detached
  // supervisor still owns a lifecycle registration.
  action requestsOnlyStep =
    if (s.phase == Sampled) record(Funded, decide(s, s.requests, true))
    else schedule(detachFirst.concat([Seal, Read]))
}
