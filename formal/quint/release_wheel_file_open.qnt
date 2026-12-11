module ReleaseWheelFileOpen {
  type Source = Regular(List[int]) | SourceFifo
  type Draft = Vacant | LinkedToPeer | Bytes(List[int]) | DraftFifo
  type Phase = Fingerprinting | OpeningSource | ClaimingDraft | Copying | Readback | Done | Waiting
  type Result = Pending | Installed | NonRegular | OccupiedDraft | Changed
  type State = { phase: Phase, source: Source, approved: List[int], opened: List[int],
    draft: Draft, published: List[int], peer: List[int], result: Result }

  var s: State

  pure val wheel = [4, 3]
  pure val previousWheel = [8]
  pure val unrelated = [7, 7]

  action init = s' = { phase: Fingerprinting, source: Regular(wheel), approved: [], opened: [],
    draft: Vacant, published: previousWheel, peer: unrelated, result: Pending }

  action replaceSource(input: Source): bool = all {
    s.phase.in(Set(Fingerprinting, OpeningSource, Copying)),
    s' = { ...s, source: input },
  }

  action openSource(nonblocking: bool): bool = all {
    s.phase.in(Set(Fingerprinting, OpeningSource)),
    s' = match s.source {
      | SourceFifo =>
        if (nonblocking) { ...s, phase: Done, result: NonRegular }
        else { ...s, phase: Waiting }
      | Regular(bytes) =>
        if (s.phase == Fingerprinting) { ...s, phase: OpeningSource, approved: bytes }
        else { ...s, phase: ClaimingDraft, opened: bytes }
    },
  }

  action occupyDraft = all {
    s.phase == ClaimingDraft,
    s' = { ...s, draft: LinkedToPeer },
  }

  action claimDraft(exclusive: bool): bool = all {
    s.phase == ClaimingDraft,
    s' = if (s.draft == LinkedToPeer and exclusive)
      { ...s, phase: Done, draft: Vacant, result: OccupiedDraft }
    else { ...s, phase: Copying },
  }

  action copyToDraft = all {
    s.phase == Copying,
    s' = if (s.draft == LinkedToPeer) { ...s, phase: Readback, peer: s.opened }
    else { ...s, phase: Readback, draft: Bytes(s.opened) },
  }

  action replaceDraft(input: Draft): bool = all {
    s.phase == Readback,
    s' = { ...s, draft: input },
  }

  pure def checkDraft(state: State, bytes: List[int]): State =
    if (bytes == state.approved)
      { ...state, phase: Done, draft: Vacant, published: bytes, result: Installed }
    else { ...state, phase: Done, draft: Vacant, result: Changed }

  action readback(nonblocking: bool): bool = all {
    s.phase == Readback,
    s' = match s.draft {
      | Bytes(bytes) => checkDraft(s, bytes)
      | LinkedToPeer => checkDraft(s, s.peer)
      | DraftFifo =>
        if (nonblocking) { ...s, phase: Done, draft: Vacant, result: NonRegular }
        else { ...s, phase: Waiting }
      | Vacant => { ...s, phase: Done, result: NonRegular }
    },
  }

  action stopped = all { s.phase.in(Set(Done, Waiting)), s' = s }

  action step = any {
    {
      nondet source = Set(Regular(wheel), Regular([4]), Regular([5, 3]), SourceFifo).oneOf()
      replaceSource(source)
    },
    openSource(true), occupyDraft, claimDraft(true), copyToDraft,
    {
      nondet draft = Set(Vacant, Bytes([4]), Bytes([5, 3]), DraftFifo).oneOf()
      replaceDraft(draft)
    },
    readback(true), stopped,
  }

  action copyFifoWith(nonblocking: bool): bool = match s.phase {
    | Fingerprinting => openSource(true)
    | OpeningSource => if (s.source == SourceFifo) openSource(nonblocking) else replaceSource(SourceFifo)
    | _ => stopped
  }

  action copyFifoStep = copyFifoWith(true)
  action blocksOpeningCopySourceStep = copyFifoWith(false)

  action occupiedDraftWith(exclusive: bool): bool = match s.phase {
    | Fingerprinting => openSource(true)
    | OpeningSource => openSource(true)
    | ClaimingDraft => if (s.draft == LinkedToPeer) claimDraft(exclusive) else occupyDraft
    | Copying => copyToDraft
    | Readback => readback(true)
    | _ => stopped
  }

  action occupiedDraftStep = occupiedDraftWith(true)
  action overwritesLinkedDraftStep = occupiedDraftWith(false)

  action readbackFifoWith(nonblocking: bool): bool = match s.phase {
    | Fingerprinting => openSource(true)
    | OpeningSource => openSource(true)
    | ClaimingDraft => claimDraft(true)
    | Copying => copyToDraft
    | Readback => if (s.draft == DraftFifo) readback(nonblocking) else replaceDraft(DraftFifo)
    | _ => stopped
  }

  action readbackFifoStep = readbackFifoWith(true)

  val Safety = all {
    s.phase != Waiting,
    (s.phase == Done) iff s.result != Pending,
    s.peer == unrelated,
    if (s.result == Installed) s.published == s.approved else s.published == previousWheel,
    (s.phase == Done) implies s.draft == Vacant,
  }
}
