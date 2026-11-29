module GitRootReapSpec {
  const RETRY_NO_CHILD: bool
  type Stage = Ready | Signalling | Waiting | Finished
  type Reply = Reaped | Transient | NoChild
  type Input = { initialLost: bool, signalLost: bool, wait: Reply }
  type State = { stage: Stage, input: Input, sends: int, waits: int,
    lost: bool, proof: bool, transientRecorded: bool, failedDrain: bool }
  var s: State

  pure val ready = { initialLost: false, signalLost: false, wait: Reaped }
  action init = s' = { stage: Ready, input: ready, sends: 0, waits: 0, lost: false,
    proof: false, transientRecorded: false, failedDrain: false }

  action start(input: Input): bool = all {
    s.stage == Ready,
    s' = if (input.initialLost) { ...s, input: input, stage: Finished, lost: true, failedDrain: true }
      else { ...s, input: input, stage: Signalling },
  }
  action signal = all {
    s.stage == Signalling,
    s' = if (s.input.signalLost) { ...s, sends: 1, stage: Finished, lost: true, failedDrain: true }
      else { ...s, sends: 1, stage: Waiting },
  }
  action wait = all {
    s.stage == Waiting,
    val reply = if (s.waits == 0) s.input.wait else Reaped
    val counted = { ...s, waits: s.waits + 1 }
    s' = match reply {
      | Reaped => { ...counted, stage: Finished, proof: true }
      | Transient => { ...counted, transientRecorded: true, failedDrain: true }
      | NoChild => { ...counted, lost: true, failedDrain: true,
          stage: if (RETRY_NO_CHILD) Waiting else Finished }
    },
  }
  action scenario(input: Input): bool = match s.stage {
    | Ready => start(input)
    | Signalling => signal
    | Waiting => wait
    | Finished => all { s.stage == Ready, s' = s }
  }
  action captureLostStep = scenario({ ...ready, initialLost: true })
  action signalLostStep = scenario({ ...ready, signalLost: true })
  action waitLostStep = scenario({ ...ready, wait: NoChild })
  action transientStep = scenario({ ...ready, wait: Transient })
  action reapedStep = scenario(ready)
  action step = {
    nondet initialLost = Bool.oneOf()
    nondet signalLost = Bool.oneOf()
    nondet reply = Set(Reaped, Transient, NoChild).oneOf()
    scenario({ initialLost: initialLost, signalLost: signalLost, wait: reply })
  }

  val Safety = all {
    s.lost implies (s.stage == Finished and not(s.proof) and s.failedDrain),
    s.input.initialLost implies (s.sends == 0 and s.waits == 0),
    (s.stage == Finished and s.input.signalLost) implies s.waits == 0,
    s.waits > 1 implies (s.input.wait == Transient and s.transientRecorded),
  }
}

module GitRootReap { import GitRootReapSpec(RETRY_NO_CHILD=false).* }
module GitRootReapRetriesLostChild { import GitRootReapSpec(RETRY_NO_CHILD=true).* }
