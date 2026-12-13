module PyPIWheelFileAccess {
  type ReadPoint = ReleaseJson | Manifest | WheelDigest | Project | WheelMetadata | License |
    CopySource | DraftDigest | DraftMetadata
  type Fault = NoFault | Fifo(ReadPoint) | LinkedDraft | ChangedCopy | ExtraDraft | LinkedReadback
  type Stage = NoStage | OwnedStage | ForeignDraft
  type Output = Absent | Prior | Approved
  type Phase = Idle | Reading(ReadPoint) | Claiming | CreatingDraft | InspectingDraft | Publishing | Done | Waiting
  type Result = Pending | NonRegular | ForeignStage | OutputExists | DigestMismatch | InventoryMismatch | Prepared
  type State = { phase: Phase, fault: Fault, stage: Stage, output: Output, before: Output,
    copiesMatch: bool, peerChanged: bool, result: Result }

  var s: State

  pure val points = Set(ReleaseJson, Manifest, WheelDigest, Project, WheelMetadata, License,
    CopySource, DraftDigest, DraftMetadata)
  pure val faults = points.map(point => Fifo(point)).union(Set(NoFault, LinkedDraft, ChangedCopy, ExtraDraft, LinkedReadback))

  pure def afterRead(point: ReadPoint): Phase = match point {
    | ReleaseJson => Reading(Manifest)
    | Manifest => Reading(WheelDigest)
    | WheelDigest => Reading(Project)
    | Project => Reading(WheelMetadata)
    | WheelMetadata => Reading(License)
    | License => Claiming
    | CopySource => CreatingDraft
    | DraftDigest => Reading(DraftMetadata)
    | DraftMetadata => InspectingDraft
  }

  action init = s' = { phase: Idle, fault: NoFault, stage: NoStage, before: Absent,
    output: Absent, copiesMatch: false, peerChanged: false, result: Pending }

  action begin(fault: Fault, before: Output): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Reading(ReleaseJson), fault: fault, before: before, output: before },
  }

  action readWithPolicy(nonblocking: bool, keepForeign: bool): bool = {
    val point = match s.phase { | Reading(current) => current | _ => ReleaseJson }
    val inDraft = point.in(Set(DraftDigest, DraftMetadata))
    all {
      s.phase == Reading(point),
      s' = if (s.fault == Fifo(point)) {
        if (not(nonblocking)) { ...s, phase: Waiting }
        else if (inDraft) { ...s, phase: Done, result: ForeignStage,
          stage: if (keepForeign) ForeignDraft else NoStage }
        else { ...s, phase: Done, result: NonRegular,
          stage: if (point == CopySource) NoStage else s.stage }
      } else if (point == DraftDigest and not(s.copiesMatch))
        { ...s, phase: Done, stage: NoStage, result: DigestMismatch }
      else { ...s, phase: afterRead(point) },
    }
  }

  action readFile = readWithPolicy(true, true)

  action claim = all {
    s.phase == Claiming,
    s' = if (s.stage == ForeignDraft) { ...s, phase: Done, result: ForeignStage }
    else if (s.output != Absent) { ...s, phase: Done, stage: NoStage, result: OutputExists }
    else { ...s, phase: Reading(CopySource), stage: OwnedStage },
  }

  action createDraft(exclusive: bool): bool = all {
    s.phase == CreatingDraft,
    s' = if (s.fault == LinkedDraft and exclusive)
      { ...s, phase: Done, stage: ForeignDraft, result: ForeignStage }
    else { ...s, phase: Reading(DraftDigest), copiesMatch: s.fault != ChangedCopy,
      peerChanged: s.peerChanged or s.fault == LinkedDraft },
  }

  action inspectDraft(checkLayout: bool): bool = all {
    s.phase == InspectingDraft,
    s' = if (checkLayout and s.fault == ExtraDraft)
      { ...s, phase: Done, stage: NoStage, result: InventoryMismatch }
    else if (checkLayout and s.fault == LinkedReadback)
      { ...s, phase: Done, stage: ForeignDraft, result: ForeignStage }
    else { ...s, phase: Publishing },
  }

  action publish = all {
    s.phase == Publishing,
    s' = { ...s, phase: Done, stage: NoStage, output: Approved, result: Prepared },
  }

  action retry = all {
    s.phase == Done,
    s' = { ...s, phase: Reading(ReleaseJson), fault: NoFault, before: s.output,
      copiesMatch: false, result: Pending },
  }

  // The unexpected entry is removed outside preparation. Normal stage
  // reclamation can then remove the remaining owned files.
  action removeForeignEntry = all {
    s.phase == Done and s.stage == ForeignDraft,
    s' = { ...s, stage: OwnedStage },
  }

  action advance = match s.phase {
    | Reading(_) => readFile
    | Claiming => claim
    | CreatingDraft => createDraft(true)
    | InspectingDraft => inspectDraft(true)
    | Publishing => publish
    | _ => s' = s
  }

  action step = if (s.phase == Idle) {
    nondet event = faults.oneOf()
    nondet before = Set(Absent, Prior).oneOf()
    begin(event, before)
  } else any { advance, retry, removeForeignEntry }

  action scenario(event: Fault): bool = if (s.phase == Idle) begin(event, Absent) else advance
  action manifestFifoStep = scenario(Fifo(Manifest))
  action occupiedDraftStep = scenario(LinkedDraft)
  action draftFifoStep = scenario(Fifo(DraftDigest))
  action blocksOpeningManifestStep = if (s.phase == Reading(Manifest))
    readWithPolicy(false, true) else manifestFifoStep
  action overwritesLinkedDraftStep = if (s.phase == CreatingDraft)
    createDraft(false) else occupiedDraftStep
  action discardsForeignDraftStep = if (s.phase == Reading(DraftDigest))
    readWithPolicy(true, false) else draftFifoStep
  action bypassesDraftInspectionStep = if (s.phase == InspectingDraft)
    inspectDraft(false) else scenario(ExtraDraft)

  val Safety = all {
    s.phase != Waiting,
    (s.phase == Done) iff s.result != Pending,
    not(s.peerChanged),
    if (s.result == Prepared)
      s.before == Absent and s.output == Approved and s.copiesMatch and s.stage == NoStage
        and not(s.fault.in(Set(ExtraDraft, LinkedReadback)))
    else s.output == s.before,
    s.result == ForeignStage implies s.stage.in(Set(ForeignDraft, OwnedStage)),
    s.phase.in(Set(Reading(ReleaseJson), Reading(Manifest), Reading(WheelDigest),
      Reading(Project), Reading(WheelMetadata), Reading(License))) implies not(s.copiesMatch),
  }
}
