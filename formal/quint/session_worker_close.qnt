module SessionWorkerClose {
  type Stage = Initial | Held | Dropping | OwnershipReleased | Closed | Observed
  type State = { stage: Stage, weakExpired: bool, locked: bool, closed: bool }
  var s: State

  action init = s' = { stage: Initial, weakExpired: false, locked: false, closed: false }

  action scenario(holdsLock: bool, trustsWeak: bool): bool = match s.stage {
    | Initial => s' = { ...s, stage: Held, locked: holdsLock }
    | Held => s' = { ...s, stage: Dropping, weakExpired: true }
    | Dropping => s' = if (trustsWeak)
        { ...s, stage: Observed }
      else { ...s, stage: OwnershipReleased, locked: false }
    | OwnershipReleased => s' = { ...s, stage: Closed, closed: true }
    | Closed => s' = { ...s, stage: Observed }
    | _ => all { s.stage == Initial, s' = s }
  }

  action owningRunStep = scenario(true, false)
  action noOwnedRunStep = scenario(false, false)
  action trustsWeakExpiryStep = scenario(true, true)
  action step = any { owningRunStep, noOwnedRunStep }

  val Safety = all {
    s.closed implies (s.weakExpired and not(s.locked)),
    s.stage == Observed implies (s.closed and not(s.locked)),
  }
}
