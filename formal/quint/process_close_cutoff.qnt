module ProcessCloseCutoffSpec {
  const IGNORE_CUTOFF: bool
  type Phase = Initial | Ready | Queued | Finished
  type Outcome = Pending | Closed | Expired | Cancelled
  type Input = { submit: int, start: int, cutoff: int, waiting: bool, reaped: bool, outputJoined: bool }
  type State = { phase: Phase, input: Input, queued: bool, closed: bool, outcome: Outcome,
    reaped: bool, outputJoined: bool }
  var s: State

  pure val normal = { submit: 1, start: 2, cutoff: 3, waiting: true, reaped: true, outputJoined: true }
  action init = s' = { phase: Initial, input: normal, queued: false, closed: false, outcome: Pending,
    reaped: false, outputJoined: false }

  action scenario(input: Input): bool = match s.phase {
    | Initial => s' = { ...s, input: input, phase: Ready, reaped: input.reaped, outputJoined: input.outputJoined }
    | Ready => {
      val mayQueue = IGNORE_CUTOFF or s.input.submit < s.input.cutoff
      s' = { ...s, queued: mayQueue, phase: if (mayQueue) Queued else Finished,
        outcome: if (mayQueue) Pending else Expired }
    }
    | Queued => {
      val mayClose = s.input.waiting and (IGNORE_CUTOFF or s.input.start < s.input.cutoff)
      s' = { ...s, closed: mayClose, phase: Finished,
        outcome: if (mayClose) Closed else if (s.input.waiting) Expired else Cancelled }
    }
    | _ => all { s.phase == Initial, s' = s }
  }

  action fundedStep = scenario(normal)
  action expiredOnEntryStep = scenario({ ...normal, submit: 3, start: 3 })
  action expiredInQueueStep = scenario({ ...normal, start: 3 })
  action cancelledStep = scenario({ ...normal, waiting: false })
  action priorFailureStep = scenario({ ...normal, start: 3, reaped: false, outputJoined: false })
  action step = any { fundedStep, expiredOnEntryStep, expiredInQueueStep, cancelledStep, priorFailureStep }

  val Safety = all {
    s.queued implies s.input.submit < s.input.cutoff,
    s.closed implies (s.input.waiting and s.queued and s.input.start < s.input.cutoff),
    s.phase != Initial implies (s.reaped == s.input.reaped and s.outputJoined == s.input.outputJoined),
  }
}

module ProcessCloseCutoff { import ProcessCloseCutoffSpec(IGNORE_CUTOFF=false).* }
module ProcessCloseWithoutCutoff { import ProcessCloseCutoffSpec(IGNORE_CUTOFF=true).* }
