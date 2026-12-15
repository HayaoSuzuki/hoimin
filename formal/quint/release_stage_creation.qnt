module ReleaseStageCreation {
  type Directory = Owned | Foreign | Missing
  type Phase = Claimed | Marker | Draft | Receipt | Confirming | Finished
  type State = { phase: Phase, path: Directory, opened: Directory,
    markedAt: Directory, draftedAt: Directory, recordedAt: Directory, admitted: bool }

  var s: State

  action init = s' = {
    phase: Claimed, path: Owned, opened: Missing, markedAt: Missing,
    draftedAt: Missing, recordedAt: Missing, admitted: false,
  }

  action replaceStage = all {
    s.phase != Finished and s.path == Owned,
    s' = { ...s, path: Foreign },
  }

  action openStage = all {
    s.phase == Claimed,
    s' = if (s.path == Owned) { ...s, phase: Marker, opened: s.path }
      else { ...s, phase: Finished },
  }

  action createMarker(useHandle: bool): bool = all {
    s.phase == Marker,
    s' = { ...s, phase: Draft, markedAt: if (useHandle) s.opened else s.path },
  }

  action createDraft(useHandle: bool): bool = all {
    s.phase == Draft,
    s' = { ...s, phase: Receipt, draftedAt: if (useHandle) s.opened else s.path },
  }

  action writeReceipt = all {
    s.phase == Receipt,
    s' = { ...s, phase: Confirming, recordedAt: s.markedAt },
  }

  action confirmStage = all {
    s.phase == Confirming,
    s' = { ...s, phase: Finished, admitted: s.path == s.opened },
  }

  action interrupt = all {
    s.phase != Finished,
    s' = { ...s, phase: Finished },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceStage, openStage, createMarker(true), createDraft(true), writeReceipt,
    confirmStage, interrupt, stopped,
  }

  action replacementWith(useHandle: bool): bool = match s.phase {
    | Claimed => openStage
    | Marker => if (s.path == Owned) replaceStage else createMarker(useHandle)
    | Draft => createDraft(useHandle)
    | Receipt => writeReceipt
    | Confirming => confirmStage
    | Finished => stopped
  }

  action refusesReplacedStageStep = replacementWith(true)
  action marksReplacedStageStep = replacementWith(false)

  // Once the stage, inventory and marker have passed validation, compare
  // the sole child's identity with both sources of evidence. Missing refers
  // to an empty legacy receipt or to a caller without a live draft claim.
  pure def canDiscard(claim: Directory, receipt: Directory, child: Directory,
      privateSlot: bool): bool = all {
    child != Missing,
    if (receipt == Missing) not(privateSlot) else child == receipt,
    claim == Missing or child == claim,
  }

  val liveClaim = if (s.admitted) Owned else Missing
  val lostClaimChangesRecovery = all {
    s.admitted,
    not(canDiscard(liveClaim, Foreign, Foreign, true)),
    canDiscard(Missing, Foreign, Foreign, true),
  }

  // Compare the two identities at both names, including a rewritten
  // receipt that agrees with a replacement. A retry has no live claim.
  def cleanupSafety(claim: Directory): bool = Set(Owned, Foreign).forall(child =>
    Set(Owned, Foreign, Missing).forall(receipt =>
      Bool.forall(privateSlot => {
        val live = canDiscard(claim, receipt, child, privateSlot)
        val restarted = canDiscard(Missing, receipt, child, privateSlot)
        all {
          restarted iff (receipt == child or (receipt == Missing and not(privateSlot))),
          live implies restarted,
          (live and s.admitted) implies child == Owned,
          (restarted and (not(s.admitted) or child == Owned)) implies live,
        }
      })))

  val Safety = all {
    s.markedAt != Foreign,
    s.draftedAt != Foreign,
    s.recordedAt != Foreign,
    s.admitted implies (s.path == Owned and s.draftedAt == Owned and s.recordedAt == Owned),
    (s.phase == Finished and s.path == Owned and s.draftedAt == Owned) implies cleanupSafety(liveClaim),
  }
}
