module ProcessWaitAuthoritySpec {
  const RETRY_LOST_ROOT: bool
  type Stage = Initial | Observed | Recovered | Finished
  type Wait = NoResult | Reaped | ExternallyReaped | OtherWaitError
  type Check = Owned | NoChild | Unavailable
  type Input = { wait: Wait, dropCheck: Check }
  type State = { stage: Stage, input: Input, authority: bool, reapObserved: bool,
    waitsAgain: bool, maySignalGroup: bool, dropSignals: bool }
  var s: State

  pure val external = { wait: ExternallyReaped, dropCheck: Owned }
  action init = s' = { stage: Initial, input: external, authority: true, reapObserved: false,
    waitsAgain: false, maySignalGroup: false, dropSignals: false }

  action observe(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: Observed, input: input,
      authority: input.wait != Reaped and input.wait != ExternallyReaped,
      reapObserved: input.wait == Reaped },
  }
  action recover = all {
    s.stage == Observed,
    val retry = s.input.wait == OtherWaitError or
      (RETRY_LOST_ROOT and s.input.wait == ExternallyReaped)
    s' = { ...s, stage: Recovered, waitsAgain: retry, maySignalGroup: retry },
  }
  action release = all {
    s.stage == Recovered,
    s' = { ...s, stage: Finished, dropSignals: s.authority and s.input.dropCheck == Owned },
  }
  action scenario(input: Input): bool = match s.stage {
    | Initial => observe(input)
    | Observed => recover
    | Recovered => release
    | Finished => all { s.stage == Initial, s' = s }
  }
  action externalReapStep = scenario(external)
  action ownReapStep = scenario({ ...external, wait: Reaped })
  action otherErrorStep = scenario({ ...external, wait: OtherWaitError })
  action dropLiveStep = scenario({ ...external, wait: NoResult })
  action dropMissingStep = scenario({ wait: NoResult, dropCheck: NoChild })
  action dropUnknownStep = scenario({ wait: NoResult, dropCheck: Unavailable })
  action step = {
    nondet wait = Set(NoResult, Reaped, ExternallyReaped, OtherWaitError).oneOf()
    nondet dropCheck = Set(Owned, NoChild, Unavailable).oneOf()
    scenario({ wait: wait, dropCheck: dropCheck })
  }

  val Safety = all {
    s.reapObserved implies s.input.wait == Reaped,
    (s.stage != Initial and s.input.wait == ExternallyReaped) implies all {
      not(s.authority), not(s.reapObserved), not(s.waitsAgain),
      not(s.maySignalGroup), not(s.dropSignals),
    },
    s.maySignalGroup implies s.authority,
    s.dropSignals implies (s.authority and s.input.dropCheck == Owned),
  }
}

module ProcessWaitAuthority { import ProcessWaitAuthoritySpec(RETRY_LOST_ROOT=false).* }
module ProcessWaitRetriesLostRoot { import ProcessWaitAuthoritySpec(RETRY_LOST_ROOT=true).* }
