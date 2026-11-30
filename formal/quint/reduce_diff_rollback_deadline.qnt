module ReduceDiffRollbackDeadline {
  type Work = Idle | Inspecting | Claimed | Finished
  type Waiter = Waiting | Skipped | Unconfirmed | Confirmed | DroppedBeforeClaim | DroppedAfterClaim
  type State = { work: Work, waiter: Waiter, now: int, cutoff: int, claimedAt: int,
    publicDiff: bool, isolated: bool, recoveryName: bool, interrupted: bool, prior: int, exit: int }

  var s: State

  action init = s' = { work: Idle, waiter: Waiting, now: 0, cutoff: 10, claimedAt: -1,
    publicDiff: true, isolated: false, recoveryName: false, interrupted: false, prior: 3, exit: 3 }

  action start = all {
    s.work == Idle and s.waiter == Waiting and s.now < s.cutoff,
    s' = { ...s, work: Inspecting },
  }

  action claimWithPolicy(ignoresDrop: bool): bool = all {
    s.work == Inspecting and s.now < s.cutoff,
    s.waiter == Waiting or (ignoresDrop and s.waiter == DroppedBeforeClaim),
    s' = { ...s, work: Claimed, claimedAt: s.now, publicDiff: false, isolated: true },
  }

  action claim = claimWithPolicy(false)

  action finish = all {
    s.work == Claimed,
    s' = { ...s, work: Finished, isolated: false },
  }

  action acknowledge = all {
    s.work == Finished and s.waiter == Waiting and s.now < s.cutoff,
    s' = { ...s, waiter: Confirmed },
  }

  action expire(wait: bool): bool = all {
    s.waiter == Waiting,
    s' = { ...s, now: s.cutoff,
      waiter: if (wait) Waiting else if (s.claimedAt < 0) Skipped else Unconfirmed,
      recoveryName: s.claimedAt >= 0 },
  }

  action dropWait = all {
    s.waiter == Waiting,
    s' = { ...s, waiter: if (s.claimedAt < 0) DroppedBeforeClaim else DroppedAfterClaim },
  }

  action interrupt = all {
    s.waiter == Waiting and not(s.interrupted),
    s' = { ...s, cutoff: if (s.now + 2 < s.cutoff) s.now + 2 else s.cutoff, interrupted: true },
  }

  action step = any { start, claim, finish, acknowledge, expire(false), interrupt, dropWait }

  action held(afterClaim: bool, shorten: bool, wait: bool): bool =
    if (s.work == Idle) start
    else if (afterClaim and s.work == Inspecting and s.waiter == Waiting) claim
    else if (shorten and not(s.interrupted)) interrupt
    else if (s.waiter == Waiting) expire(wait)
    else s' = s

  action beforeClaimStep = held(false, false, false)
  action afterClaimStep = held(true, false, false)
  action interruptStep = held(false, true, false)
  action waitsPastCutoffStep = held(false, false, true)
  action alreadyExpiredStep = if (s.waiter == Waiting) expire(false) else s' = s

  action dropped(afterClaim: bool, ignoresDrop: bool): bool =
    if (s.work == Idle) start
    else if (afterClaim and s.work == Inspecting and s.waiter == Waiting) claim
    else if (s.waiter == Waiting) dropWait
    else if (s.work == Claimed) finish
    else if (ignoresDrop and s.work == Inspecting) claimWithPolicy(true)
    else s' = s

  action droppedBeforeClaimStep = dropped(false, false)
  action droppedAfterClaimStep = dropped(true, false)
  action claimsAfterDropStep = dropped(false, true)

  action completesStep = match s.work {
    | Idle => start
    | Inspecting => claim
    | Claimed => finish
    | Finished => if (s.waiter == Waiting) acknowledge else s' = s
  }

  action finishesAfterReturnStep = if (s.waiter == Unconfirmed and s.work == Claimed) finish
    else afterClaimStep

  val Safety = all {
    s.exit == s.prior,
    s.cutoff <= 10,
    s.waiter == Waiting implies s.now < s.cutoff,
    s.waiter == Confirmed implies s.work == Finished,
    s.waiter.in(Set(Skipped, DroppedBeforeClaim)) implies (s.claimedAt < 0 and s.publicDiff),
    s.recoveryName implies (s.waiter == Unconfirmed and s.claimedAt >= 0),
    s.isolated implies s.claimedAt >= 0,
    s.claimedAt >= 0 implies s.claimedAt < s.cutoff,
  }
}
