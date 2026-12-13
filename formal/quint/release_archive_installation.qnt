module ReleaseArchiveInstallation {
  type Image = Absent | Prior | Approved | Short | Grown | SameSizeEdit | WrongNames
  type Scenario = Exact | Shrinks | GrowsInZip | GrowsInTar | Edited | Renamed |
    ReadError | CloseError | ReplaceError | SourceFifo | SwapToFifo | LinkedDraft | ReadbackFifo
  type Phase = Idle | ClaimingDraft | OpeningMember | Writing | OpeningReadback | Verifying | Replacing | Done | Waiting
  type Result = Pending | WriteFailed | OccupiedDraft | VerificationFailed | ReplaceFailed | Installed
  type State = { scenario: Scenario, phase: Phase, prior: Image, output: Image, candidate: Image,
    result: Result, sourceFifo: bool, peerChanged: bool, retried: bool }

  var s: State
  pure val initial: State = { scenario: Exact, phase: Idle, prior: Prior, output: Prior,
    candidate: Absent, result: Pending, sourceFifo: false, peerChanged: false, retried: false }
  pure val scenarios = Set(Exact, Shrinks, GrowsInZip, GrowsInTar, Edited, Renamed,
    ReadError, CloseError, ReplaceError, SourceFifo, SwapToFifo, LinkedDraft, ReadbackFifo)
  action init = s' = initial

  action begin(scenario: Scenario, old: Image): bool = all {
    s.phase == Idle,
    s' = { ...initial, scenario: scenario, phase: ClaimingDraft, prior: old, output: old,
      sourceFifo: scenario == SourceFifo },
  }

  pure def written(scenario: Scenario): Image = match scenario {
    | Shrinks => Short
    | GrowsInZip => Grown
    | Edited => SameSizeEdit
    | Renamed => WrongNames
    | ReadError => Short
    | _ => Approved
  }

  action claimDraft(exclusive: bool): bool = all {
    s.phase == ClaimingDraft,
    s' = if (s.scenario == LinkedDraft and exclusive)
      { ...s, phase: Done, result: OccupiedDraft }
    else { ...s, phase: OpeningMember, peerChanged: s.peerChanged or s.scenario == LinkedDraft },
  }

  action openMember(nonblocking: bool): bool = all {
    s.phase == OpeningMember,
    s' = if (s.sourceFifo) {
      if (nonblocking) { ...s, phase: Done, result: WriteFailed } else { ...s, phase: Waiting }
    } else { ...s, phase: Writing },
  }

  action substituteOpenedSource = all {
    s.phase == Writing,
    s.scenario == SwapToFifo,
    not(s.sourceFifo),
    s' = { ...s, sourceFifo: true },
  }

  action writeWithHandle(sameHandle: bool): bool = all {
    s.phase == Writing,
    (s.scenario == SwapToFifo) implies s.sourceFifo,
    s' = if (s.sourceFifo and not(sameHandle)) { ...s, phase: Waiting }
    else if (Set(ReadError, CloseError).contains(s.scenario))
      { ...s, phase: Done, result: WriteFailed }
    else { ...s, phase: OpeningReadback, candidate: written(s.scenario) },
  }

  action write = writeWithHandle(true)

  action openReadback(nonblocking: bool): bool = all {
    s.phase == OpeningReadback,
    s' = if (s.scenario == ReadbackFifo) {
      if (nonblocking) { ...s, phase: Done, candidate: Absent, result: VerificationFailed }
      else { ...s, phase: Waiting }
    } else { ...s, phase: Verifying },
  }

  action verify(sizesOnly: bool): bool = all {
    s.phase == Verifying,
    val matches = s.candidate == Approved or (sizesOnly and s.candidate == SameSizeEdit)
    s' = if (matches) { ...s, phase: Replacing }
      else { ...s, phase: Done, candidate: Absent, result: VerificationFailed },
  }

  action replace = all {
    s.phase == Replacing,
    s' = if (s.scenario == ReplaceError)
      { ...s, phase: Done, candidate: Absent, result: ReplaceFailed }
    else { ...s, phase: Done, candidate: Absent, output: s.candidate, result: Installed },
  }

  action retry = all {
    s.phase == Done and s.result != Installed and not(s.retried),
    s' = { ...s, phase: ClaimingDraft, scenario: Exact, sourceFifo: false, retried: true, result: Pending },
  }

  action advance(sizesOnly: bool): bool = match s.phase {
    | ClaimingDraft => claimDraft(true)
    | OpeningMember => openMember(true)
    | Writing => if (s.scenario == SwapToFifo and not(s.sourceFifo)) substituteOpenedSource else write
    | OpeningReadback => openReadback(true)
    | Verifying => verify(sizesOnly)
    | Replacing => replace
    | _ => s' = s
  }

  action step = if (s.phase == Idle) {
    nondet scenario = scenarios.oneOf()
    nondet prior = Set(Absent, Prior).oneOf()
    begin(scenario, prior)
  } else if (s.phase == Done and s.result != Installed and not(s.retried)) retry
  else advance(false)

  action sameSizeEditStep =
    if (s.phase == Idle) begin(Edited, Prior)
    else if (s.phase == Done and s.result != Installed and not(s.retried)) retry
    else advance(false)

  action sizeOnlyVerificationStep =
    if (s.phase == Idle) begin(Edited, Prior) else advance(true)

  action sourceSubstitutionStep =
    if (s.phase == Idle) begin(SwapToFifo, Prior) else advance(false)

  action linkedDraftStep =
    if (s.phase == Idle) begin(LinkedDraft, Prior) else advance(false)

  action readbackFifoStep =
    if (s.phase == Idle) begin(ReadbackFifo, Prior) else advance(false)

  action reopensSourceStep =
    if (s.phase == Writing and s.sourceFifo) writeWithHandle(false) else sourceSubstitutionStep

  action truncatesLinkedDraftStep =
    if (s.phase == ClaimingDraft) claimDraft(false) else linkedDraftStep

  action blockingReadbackStep =
    if (s.phase == OpeningReadback) openReadback(false) else readbackFifoStep

  val Safety = all {
    s.phase != Waiting,
    not(s.peerChanged),
    (s.phase == Done) iff s.result != Pending,
    (s.phase == Replacing) implies s.candidate == Approved,
    s.output == (if (s.result == Installed) Approved else s.prior),
    (s.phase == Done) implies s.candidate == Absent,
  }
}
