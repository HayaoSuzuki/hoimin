module ReleasePrivateDraftHandoff {
  type Entry = Empty | Approved | DraftReplacement | PrivateReplacement | Contender
  type Phase = Ready | Captured | Verified | Rejected | Installed | Interrupted
    | AfterDraftRemoval | AfterMarkerRemoval | UnexpectedContents | ChangedIdentity
    | MissingReceipt | Finished
  type State = { phase: Phase, draft: Entry, privateDraft: Entry, output: Entry,
    hasReceipt: bool, reclaimed: Entry, accepted: bool }

  var s: State

  action init = s' = { phase: Ready, draft: Approved, privateDraft: Empty,
    output: Empty, hasReceipt: true, reclaimed: Empty, accepted: false }

  action replaceDraft = all {
    s.phase == Ready and s.draft == Approved,
    s' = { ...s, draft: DraftReplacement },
  }

  action occupyDraft = all {
    s.draft == Empty and (s.phase == Captured or s.phase == Verified or s.phase == Rejected),
    s' = { ...s, draft: Contender },
  }

  action capture = all {
    s.phase == Ready and s.privateDraft == Empty,
    s' = { ...s, phase: Captured, privateDraft: s.draft, draft: Empty },
  }

  action verify = all {
    s.phase == Captured,
    s' = { ...s, phase: if (s.privateDraft == Approved) Verified else Rejected },
  }

  action restore = all {
    s.phase == Rejected,
    s' = if (s.draft == Empty)
      { ...s, phase: Finished, draft: s.privateDraft, privateDraft: Empty }
      else { ...s, phase: Finished },
  }

  action replacePrivateName = all {
    s.phase == Verified and s.privateDraft == Approved,
    s' = { ...s, privateDraft: PrivateReplacement },
  }

  action occupyOutput = all {
    s.output == Empty and (s.phase == Captured or s.phase == Verified),
    s' = { ...s, output: Contender },
  }

  action publish = all {
    s.phase == Verified,
    s' = if (s.output == Empty)
      { ...s, phase: Installed, output: s.privateDraft, privateDraft: Empty }
      else { ...s, phase: Interrupted },
  }

  action confirm = all {
    s.phase == Installed,
    s' = { ...s, phase: Finished, accepted: s.output == Approved },
  }

  action interrupt = all {
    s.phase == Captured or s.phase == Verified or s.phase == Rejected,
    s' = { ...s, phase: Interrupted },
  }

  action loseReceipt = all {
    s.phase == Interrupted and s.hasReceipt,
    s' = { ...s, hasReceipt: false },
  }

  action recover(checkReceipt: bool): bool = all {
    s.phase == Interrupted,
    s.privateDraft != Empty,
    s' = if (s.draft != Empty) { ...s, phase: UnexpectedContents }
      else if (checkReceipt and not(s.hasReceipt)) { ...s, phase: MissingReceipt }
      else if (checkReceipt and s.privateDraft != Approved) { ...s, phase: ChangedIdentity }
      else { ...s, phase: AfterDraftRemoval, reclaimed: s.privateDraft, privateDraft: Empty },
  }

  // A restart re-lists the stage. hasReceipt records the evidence at the
  // original reclaim, even after the marker itself has been unlinked.
  val betweenRemovals = s.phase == AfterDraftRemoval or s.phase == AfterMarkerRemoval
  val vacant = s.draft == Empty and s.privateDraft == Empty

  action reuseName(privateSlot: bool): bool = all {
    betweenRemovals,
    if (privateSlot) s.privateDraft == Empty else s.draft == Empty,
    s' = if (privateSlot) { ...s, privateDraft: Contender } else { ...s, draft: Contender },
  }

  action resume(reinspect: bool): bool = all {
    betweenRemovals,
    s' = if (vacant)
      { ...s, phase: if (s.phase == AfterDraftRemoval) AfterMarkerRemoval else Finished }
      else if (not(reinspect))
        { ...s, phase: Finished, reclaimed: if (s.draft != Empty) s.draft else s.privateDraft,
          draft: Empty, privateDraft: Empty }
      else if (s.phase == AfterMarkerRemoval or (s.draft != Empty and s.privateDraft != Empty))
        { ...s, phase: UnexpectedContents }
      else { ...s, phase: ChangedIdentity },
  }

  action directPublish = all {
    s.phase == Ready and s.output == Empty,
    s' = { ...s, phase: Installed, output: s.draft, draft: Empty },
  }

  val refused = s.phase.in(Set(UnexpectedContents, ChangedIdentity, MissingReceipt))
  action stopped = all { s.phase == Finished or refused, s' = s }

  action step = any {
    replaceDraft, occupyDraft, capture, verify, restore, replacePrivateName, occupyOutput,
    publish, confirm, interrupt, loseReceipt, recover(true),
    reuseName(false), reuseName(true), resume(true), stopped,
  }

  action draftSwap(verifyPrivate: bool): bool = match s.phase {
    | Ready => if (s.draft == Approved) replaceDraft
      else if (verifyPrivate) capture else directPublish
    | Captured => verify
    | Rejected => restore
    | Verified => publish
    | Installed => confirm
    | Interrupted => recover(true)
    | _ => stopped
  }

  action keepsReplacementPrivateStep = draftSwap(true)
  action publishesReplacedDraftStep = draftSwap(false)

  action retryAfterReuseStep = match s.phase {
    | Ready => capture
    | Captured => interrupt
    | Interrupted => recover(true)
    | AfterDraftRemoval => resume(true)
    | AfterMarkerRemoval => if (vacant) reuseName(true) else resume(true)
    | _ => stopped
  }

  val refusedReuse = refused and s.reclaimed == Approved and not(vacant)
  val cleaned = s.phase == Finished and s.reclaimed == Approved

  val Safety = all {
    s.output != DraftReplacement,
    s.accepted implies s.output == Approved,
    s.reclaimed != Empty implies s.reclaimed == Approved and s.hasReceipt,
    cleaned implies vacant,
    refused implies not(vacant),
    s.phase == MissingReceipt implies not(s.hasReceipt) and s.reclaimed == Empty,
    s.phase == ChangedIdentity implies s.hasReceipt and (s.draft == Empty or s.privateDraft == Empty),
    (refused and s.draft != Empty and s.privateDraft != Empty) implies s.phase == UnexpectedContents,
  }
}
