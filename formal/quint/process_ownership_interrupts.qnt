module ProcessOwnershipInterruptsSpec {
  const RETRY_WITHOUT_BOUND: bool
  pure val maxAttempts = 8
  type Outcome = Checking | Sent | Released | Missing | Failed | Interrupted
  type State = { attempts: int, outcome: Outcome, revoked: bool }
  var s: State

  action init = s' = { attempts: 0, outcome: Checking, revoked: false }

  action interrupted = all {
    s.outcome == Checking,
    s.attempts < maxAttempts,
    val attempts = s.attempts + 1
    s' = { ...s, attempts: attempts,
      outcome: if (attempts == maxAttempts and not(RETRY_WITHOUT_BOUND)) Interrupted else Checking },
  }
  action checked(outcome: Outcome): bool = all {
    s.outcome == Checking,
    s.attempts < maxAttempts,
    s' = { attempts: s.attempts + 1, outcome: outcome, revoked: outcome == Missing },
  }
  action release = all {
    s.outcome == Checking,
    s' = { ...s, outcome: Released, revoked: true },
  }
  action step = any { interrupted, checked(Sent), checked(Missing), checked(Failed), release }

  action interruptedStep = if (s.outcome == Checking) interrupted else s' = s
  action thenSentStep =
    if (s.attempts == 0) interrupted
    else if (s.outcome == Checking) checked(Sent)
    else s' = s
  action thenMissingStep =
    if (s.attempts == 0) interrupted
    else if (s.outcome == Checking) checked(Missing)
    else s' = s
  action thenFailedStep =
    if (s.attempts == 0) interrupted
    else if (s.outcome == Checking) checked(Failed)
    else s' = s
  action thenReleasedStep =
    if (s.attempts == 0) interrupted
    else if (s.outcome == Checking) release
    else s' = s

  val Safety = all {
    s.attempts <= maxAttempts,
    s.attempts == maxAttempts implies s.outcome != Checking,
    s.revoked == s.outcome.in(Set(Released, Missing)),
    s.outcome == Interrupted implies s.attempts == maxAttempts,
  }
}

module ProcessOwnershipInterrupts {
  import ProcessOwnershipInterruptsSpec(RETRY_WITHOUT_BOUND=false).*
}
module ProcessOwnershipInterruptsUnbounded {
  import ProcessOwnershipInterruptsSpec(RETRY_WITHOUT_BOUND=true).*
}
