module BuildAttestationFileAccess {
  type Operation = Stage | VerifyUpload
  type Entry = Vacant | Regular | Fifo | Linked
  type Access = Read | Create | Inspect
  type Point = Download | SelectedBundle | VerifiedWheel | Sidecar | CopySource |
    DraftName | DraftDigest | DraftInventory | UploadSidecar | UploadWheel | UploadBundle
  type Phase = Idle | Opening(Point) | Authenticating | SettingAttributes |
    ComparingDigests | Publishing | Done | Waiting
  type Output = Absent | Existing | Approved
  type State = { phase: Phase, operation: Operation, before: Output, output: Output,
    accepted: bool, verified: bool, peerChanged: bool, foreignPresent: bool, retained: bool,
    relinkedAfterCopy: bool }

  var s: State

  pure def access(point: Point): Access = match point {
    | SelectedBundle => Create
    | Sidecar => Create
    | DraftName => Create
    | UploadBundle => Create
    | DraftInventory => Inspect
    | _ => Read
  }

  pure def following(point: Point): Phase = match point {
    | Download => Opening(SelectedBundle)
    | SelectedBundle => Opening(VerifiedWheel)
    | VerifiedWheel => Authenticating
    | Sidecar => Opening(CopySource)
    | CopySource => Opening(DraftName)
    | DraftName => SettingAttributes
    | DraftDigest => ComparingDigests
    | DraftInventory => Publishing
    | UploadSidecar => Opening(UploadWheel)
    | UploadWheel => Opening(UploadBundle)
    | UploadBundle => Authenticating
  }

  pure def allowed(point: Point): Set[Entry] = match access(point) {
    | Read => Set(Regular, Fifo)
    | Create => Set(Vacant, Linked)
    | Inspect => Set(Regular, Linked)
  }

  action init = s' = { phase: Idle, operation: Stage, before: Absent, output: Absent,
    accepted: false, verified: false, peerChanged: false, foreignPresent: false, retained: false,
    relinkedAfterCopy: false }

  action startStaging = all {
    s.phase.in(Set(Idle, Done)),
    s' = { ...s, operation: Stage, before: s.output, accepted: false, verified: false,
      relinkedAfterCopy: false,
      phase: if (s.output == Absent and not(s.retained)) Opening(Download) else Done },
  }

  action occupiedOutput = all {
    s.phase == Idle,
    s' = { ...s, phase: Done, before: Existing, output: Existing },
  }

  action startUploadCheck = all {
    s.phase == Done and s.output == Approved,
    s' = { ...s, operation: VerifyUpload, phase: Opening(UploadSidecar), before: s.output,
      accepted: false, verified: false },
  }

  action useFileWithPolicy(point: Point, entry: Entry, nonblocking: bool,
    exclusive: bool, checkLinks: bool, keepForeign: bool): bool = {
    val readsPipe = access(point) == Read and entry == Fifo
    val occupied = access(point) == Create and entry == Linked
    val linkedAtInventory = point == DraftInventory and (entry == Linked or s.relinkedAfterCopy)
    val foreign = (entry == Linked and point == DraftName) or linkedAtInventory
    all {
      s.phase == Opening(point),
      entry.in(allowed(point)),
      s' = if (readsPipe and not(nonblocking)) { ...s, phase: Waiting }
        else if (readsPipe or (occupied and exclusive) or (linkedAtInventory and checkLinks))
          { ...s, phase: Done, foreignPresent: foreign, retained: foreign and keepForeign }
        else { ...s, phase: following(point), peerChanged: s.peerChanged or occupied,
          foreignPresent: s.foreignPresent or foreign },
    }
  }

  action useFile(point: Point, entry: Entry): bool =
    useFileWithPolicy(point, entry, true, true, true, true)

  action authenticate(verified: bool): bool = all {
    s.phase == Authenticating,
    s' = { ...s, verified: verified, accepted: verified and s.operation == VerifyUpload,
      phase: if (verified and s.operation == Stage) Opening(Sidecar) else Done },
  }

  action setAttributes(relinked: bool, useDescriptor: bool): bool = all {
    s.phase == SettingAttributes,
    s' = { ...s, phase: Opening(DraftDigest), relinkedAfterCopy: relinked,
      peerChanged: s.peerChanged or (relinked and not(useDescriptor)) },
  }

  action compareDigests(matchApproved: bool): bool = all {
    s.phase == ComparingDigests,
    s' = if (matchApproved) { ...s, phase: Opening(DraftInventory) }
      else { ...s, phase: Done, foreignPresent: s.relinkedAfterCopy, retained: s.relinkedAfterCopy },
  }

  action publish = all {
    s.phase == Publishing,
    s' = { ...s, phase: Done, accepted: true, output: Approved },
  }

  // Removing the unexpected entry is external to staging and to upload checks.
  action removeForeign = all {
    s.phase == Done and s.foreignPresent,
    s' = { ...s, foreignPresent: false, retained: false, relinkedAfterCopy: false },
  }

  action step = match s.phase {
    | Idle => any { startStaging, occupiedOutput }
    | Opening(point) => {
      nondet entry = allowed(point).oneOf()
      useFile(point, entry)
    }
    | Authenticating => {
      nondet verified = Bool.oneOf()
      authenticate(verified)
    }
    | SettingAttributes => {
      nondet relinked = Bool.oneOf()
      setAttributes(relinked, true)
    }
    | ComparingDigests => {
      nondet matchApproved = Bool.oneOf()
      compareDigests(matchApproved)
    }
    | Publishing => publish
    | Done => any { startStaging, startUploadCheck, removeForeign }
    | Waiting => s' = s
  }

  action scenario(fault: Point, invalidEntry: Entry, checkUpload: bool,
    nonblocking: bool, exclusive: bool, checkLinks: bool, keepForeign: bool): bool =
    match s.phase {
      | Idle => startStaging
      | Opening(point) => {
        val normal = if (access(point) == Create) Vacant else Regular
        useFileWithPolicy(point, if (point == fault) invalidEntry else normal,
          nonblocking, exclusive, checkLinks, keepForeign)
      }
      | Authenticating => authenticate(true)
      | SettingAttributes => setAttributes(false, true)
      | ComparingDigests => compareDigests(true)
      | Publishing => publish
      | Done => if (checkUpload and s.operation == Stage) startUploadCheck else s' = s
      | Waiting => s' = s
    }

  action linkedReadbackStep = scenario(DraftInventory, Linked, false, true, true, true, true)
  action uploadPipeStep = scenario(UploadWheel, Fifo, true, true, true, true, true)
  action blocksOnPipeStep = scenario(Download, Fifo, false, false, true, true, true)
  action truncatesOccupiedBundleStep = scenario(SelectedBundle, Linked, false, true, false, true, true)
  action skipsDraftLinkCheckStep = scenario(DraftInventory, Linked, false, true, true, false, true)
  action discardsForeignDraftStep = scenario(DraftName, Linked, false, true, true, true, false)
  action relinksBeforeAttributesStep = if (s.phase == SettingAttributes)
    setAttributes(true, true) else scenario(DraftInventory, Regular, false, true, true, true, true)
  action updatesReplacementAttributesStep = if (s.phase == SettingAttributes)
    setAttributes(true, false) else relinksBeforeAttributesStep

  val Safety = all {
    s.phase != Waiting,
    not(s.peerChanged),
    s.foreignPresent == s.retained,
    s.foreignPresent implies s.output == Absent and not(s.accepted) and s.phase == Done,
    s.accepted implies s.phase == Done and s.verified and not(s.retained),
    if (s.operation == Stage and s.accepted)
      s.before == Absent and s.output == Approved
    else s.before == s.output,
    s.operation == VerifyUpload implies s.before == Approved,
  }
}
