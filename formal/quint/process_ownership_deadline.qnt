module ProcessOwnershipDeadline {
  type Reply = Owned | NotChild | Interrupted
  type Outcome = Checking | Sent | Missing | Released | TimedOut | Exhausted
  type State = { started: bool, budget: int, attempts: int, revoked: bool,
    replies: List[Reply], outcome: Outcome }
  var s: State

  pure val retryThenOwned = [Interrupted, Owned]
  pure val interruptionLimit = [Interrupted, Interrupted, Interrupted, Interrupted,
    Interrupted, Interrupted, Interrupted, Interrupted]

  action init = s' = { started: false, budget: 0, attempts: 0, revoked: false, replies: [], outcome: Checking }

  action prepare(budget: int, replies: List[Reply], revoked: bool): bool = all {
    not(s.started),
    s' = { ...s, started: true, budget: budget, replies: replies, revoked: revoked },
  }

  action probe(legacy: bool): bool = all {
    s.started and s.outcome == Checking,
    s' = if (s.revoked) { ...s, outcome: Released }
      else if (s.attempts == s.budget and not(legacy)) { ...s, outcome: TimedOut }
      else {
        val attempted = { ...s, attempts: s.attempts + 1 }
        match s.replies.nth(s.attempts) {
          | Owned => { ...attempted, outcome: Sent }
          | NotChild => { ...attempted, outcome: Missing, revoked: true }
          | Interrupted => { ...attempted, outcome: if (attempted.attempts == 8) Exhausted else Checking }
        }
      },
  }

  action scenario(budget: int, replies: List[Reply], revoked: bool, legacy: bool): bool =
    if (not(s.started)) prepare(budget, replies, revoked)
    else if (s.outcome != Checking) s' = s
    else probe(legacy)

  action beforeProbeStep = scenario(0, retryThenOwned, false, false)
  action afterInterruptStep = scenario(1, retryThenOwned, false, false)
  action retryStep = scenario(2, retryThenOwned, false, false)
  action releasedStep = scenario(0, retryThenOwned, true, false)
  action missingStep = scenario(2, [Interrupted, NotChild], false, false)
  action exhaustedStep = scenario(8, interruptionLimit, false, false)
  action legacyStep = scenario(1, retryThenOwned, false, true)

  action step = any {
    all {
      nondet budget = Set(0, 1, 2, 8).oneOf()
      nondet replies = Set(retryThenOwned, [Interrupted, NotChild], interruptionLimit).oneOf()
      nondet revoked = Bool.oneOf()
      prepare(budget, replies, revoked),
    },
    probe(false),
  }

  val Safety = all {
    s.attempts <= s.budget,
    s.attempts <= 8,
    s.outcome == TimedOut implies not(s.revoked),
    s.outcome == Sent implies not(s.revoked) and s.replies.nth(s.attempts - 1) == Owned,
    s.outcome == Exhausted implies s.attempts == 8,
  }
}
