module ProcessGroupDispatchSpec {
  const TRUST_QUEUED_CHECK: bool
  type Stage = Ready | Queued | Finished
  type State = { stage: Stage, ownsChild: bool, revoked: bool,
    ownedAtExecution: bool, revokedAtExecution: bool, sent: bool }
  var s: State

  action init = s' = { stage: Ready, ownsChild: true, revoked: false,
    ownedAtExecution: false, revokedAtExecution: false, sent: false }

  action submit = all {
    s.stage == Ready,
    s' = { ...s, stage: Queued },
  }
  action externalReap = all {
    s.stage == Queued,
    s.ownsChild,
    s' = { ...s, ownsChild: false },
  }
  action releaseOwner = all {
    s.stage == Queued,
    not(s.revoked),
    s' = { ...s, revoked: true },
  }
  action execute = all {
    s.stage == Queued,
    s' = { ...s, stage: Finished, ownedAtExecution: s.ownsChild,
      revokedAtExecution: s.revoked,
      revoked: s.revoked or not(s.ownsChild),
      sent: TRUST_QUEUED_CHECK or (not(s.revoked) and s.ownsChild) },
  }
  action step = any { submit, externalReap, releaseOwner, execute }

  action ownedStep = if (s.stage == Ready) submit else execute
  action reapedWhileQueuedStep =
    if (s.stage == Ready) submit
    else if (s.stage == Queued and s.ownsChild) externalReap
    else execute
  action releasedWhileQueuedStep =
    if (s.stage == Ready) submit
    else if (s.stage == Queued and not(s.revoked)) releaseOwner
    else execute

  val Safety = all {
    s.sent implies (s.ownedAtExecution and not(s.revokedAtExecution)),
    (s.stage == Finished and not(s.ownedAtExecution)) implies s.revoked,
  }
}

module ProcessGroupDispatch { import ProcessGroupDispatchSpec(TRUST_QUEUED_CHECK=false).* }
module ProcessGroupDispatchTrustsQueue { import ProcessGroupDispatchSpec(TRUST_QUEUED_CHECK=true).* }
