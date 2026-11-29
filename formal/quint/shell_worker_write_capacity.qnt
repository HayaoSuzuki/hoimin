module ShellWorkerWriteCapacity {
  type Phase = Initial | Ready | LeftPending | RightDecided | Complete | Stopped
  type Input = { other: int, leftOld: int, rightOld: int, leftNew: int, rightNew: int, leftWritten: int }
  type State = { phase: Phase, input: Input, limit: int, visible: int, pending: int,
    leftGranted: bool, rightGranted: bool, leftLength: int, rightLength: int }
  var s: State

  action init = s' = { phase: Initial, limit: 100,
    input: { other: 0, leftOld: 0, rightOld: 0, leftNew: 0, rightNew: 0, leftWritten: 0 },
    visible: 0, pending: 0, leftGranted: false, rightGranted: false, leftLength: 0, rightLength: 0 }

  action scenario(input: Input, ignorePending: bool): bool = match s.phase {
    | Initial => s' = { ...s, phase: Ready, input: input, leftLength: input.leftOld,
      rightLength: input.rightOld, visible: input.other + input.leftOld + input.rightOld }
    | Ready => {
      val visible = s.visible - s.leftLength
      val allowed = visible + s.input.leftNew < s.limit
      s' = { ...s, phase: if (allowed) LeftPending else Stopped, leftGranted: allowed,
        visible: visible, leftLength: 0, pending: if (allowed) s.input.leftNew else 0 }
    }
    | LeftPending => {
      val visible = s.visible - s.rightLength
      val claimed = if (ignorePending) 0 else s.pending
      val allowed = visible + claimed + s.input.rightNew < s.limit
      val written = if (allowed) s.input.rightNew else 0
      s' = { ...s, phase: RightDecided, rightGranted: allowed, rightLength: written,
        visible: visible + written }
    }
    | RightDecided => s' = { ...s, phase: Complete, leftLength: s.input.leftWritten,
      visible: s.visible + s.input.leftWritten, pending: 0 }
    | _ => all { s.phase == Initial, s' = s }
  }

  pure val usual = { other: 40, leftOld: 20, rightOld: 20, leftNew: 35, rightNew: 30, leftWritten: 35 }
  action bothFitStep = scenario({ ...usual, other: 25 }, false)
  action pendingBlocksSecondStep = scenario(usual, false)
  action firstRefusedStep = scenario({ ...usual, other: 45 }, false)
  action partialWriteStep = scenario({ ...usual, leftWritten: 10 }, false)
  action ignoresOutstandingStep = scenario(usual, true)

  action step = any { bothFitStep, pendingBlocksSecondStep, firstRefusedStep, partialWriteStep }

  val Safety = all {
    s.visible == s.input.other + s.leftLength + s.rightLength,
    s.visible + s.pending < s.limit,
    s.leftLength <= (if (s.leftGranted) s.input.leftNew else s.input.leftOld),
    s.rightGranted implies s.leftGranted,
    s.phase == Complete implies s.pending == 0,
  }
}
