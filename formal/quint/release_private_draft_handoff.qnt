module ReleasePrivateDraftHandoff {
  type Entry = Empty | Approved | DraftReplacement | PrivateReplacement | Contender
  type Phase = Ready | Captured | Verified | Rejected | Installed | Interrupted | Finished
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
    s' = if (s.draft == Empty and s.privateDraft != Empty and
        (not(checkReceipt) or (s.hasReceipt and s.privateDraft == Approved)))
      { ...s, phase: Finished, reclaimed: s.privateDraft, privateDraft: Empty }
      else { ...s, phase: Finished },
  }

  action directPublish = all {
    s.phase == Ready and s.output == Empty,
    s' = { ...s, phase: Installed, output: s.draft, draft: Empty },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceDraft, occupyDraft, capture, verify, restore, replacePrivateName, occupyOutput,
    publish, confirm, interrupt, loseReceipt, recover(true), stopped,
  }

  action draftSwap(verifyPrivate: bool): bool = match s.phase {
    | Ready => if (s.draft == Approved) replaceDraft
      else if (verifyPrivate) capture else directPublish
    | Captured => verify
    | Rejected => restore
    | Verified => publish
    | Installed => confirm
    | Interrupted => recover(true)
    | Finished => stopped
  }

  action keepsReplacementPrivateStep = draftSwap(true)
  action publishesReplacedDraftStep = draftSwap(false)

  val Safety = all {
    s.output != DraftReplacement,
    s.accepted implies s.output == Approved,
    s.reclaimed != Empty implies s.reclaimed == Approved and s.hasReceipt,
  }
}
