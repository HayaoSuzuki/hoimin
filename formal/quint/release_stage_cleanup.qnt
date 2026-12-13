module ReleaseStageCleanup {
  type Directory = Owned | Foreign | Missing
  type Phase = Inspecting | Draft | Marker | Removal | Removing | Finished
  type Outcome = Pending | Reclaimed | PublicationCollision | CleanupFailed
  type State = { phase: Phase, path: Directory, opened: Directory,
    hasDraft: bool, unlinkedMarker: Directory, authorizedRemoval: Directory,
    parentMoved: bool, removed: Directory, removedFromReplacementParent: bool,
    collision: bool, draftBusy: bool, outcome: Outcome }

  var s: State

  action init = s' = {
    phase: Inspecting, path: Owned, opened: Missing,
    hasDraft: true, unlinkedMarker: Missing, authorizedRemoval: Missing,
    parentMoved: false, removed: Missing, removedFromReplacementParent: false,
    collision: false, draftBusy: false, outcome: Pending,
  }

  action replaceStage = all {
    s.phase != Finished and s.path == Owned,
    s' = { ...s, path: Foreign },
  }

  action openStage = all {
    s.phase == Inspecting,
    s' = if (s.path == Owned) { ...s, phase: Draft, opened: s.path }
      else { ...s, phase: Finished, outcome: CleanupFailed },
  }

  action holdDraftLock = all {
    s.phase == Draft,
    not(s.draftBusy),
    s' = { ...s, draftBusy: true },
  }

  action discardDraft(bindStage: bool): bool = {
    val stage = if (bindStage) s.opened else if (s.parentMoved) Foreign else s.path
    all {
      s.phase == Draft,
      s' = if (stage == Owned and not(s.draftBusy)) { ...s, phase: Marker, hasDraft: false }
        else { ...s, phase: Finished, outcome: CleanupFailed },
    }
  }

  action unlinkMarker(bindIdentity: bool): bool = all {
    s.phase == Marker,
    s' = { ...s, phase: Removal, unlinkedMarker: if (bindIdentity) s.opened else s.path },
  }

  action authorizeRemoval(bindIdentity: bool): bool = all {
    s.phase == Removal,
    s' = if (not(bindIdentity) or s.path == s.opened)
      { ...s, phase: Removing, authorizedRemoval: s.path }
      else { ...s, phase: Finished, outcome: CleanupFailed },
  }

  action collideAndMoveParent = all {
    s.phase == Inspecting and not(s.collision),
    s' = { ...s, collision: true, parentMoved: true },
  }

  action moveParent = all {
    s.phase == Removing and not(s.parentMoved),
    s' = { ...s, parentMoved: true },
  }

  action removeName(bindParent: bool): bool = {
    val reopened = not(bindParent) and s.parentMoved
    all {
      s.phase == Removing,
      s' = { ...s, phase: Finished,
        removed: if (reopened) Foreign else s.path,
        removedFromReplacementParent: reopened,
        outcome: if (s.collision) PublicationCollision else Reclaimed },
    }
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceStage, openStage, holdDraftLock, discardDraft(true), unlinkMarker(true),
    authorizeRemoval(true), collideAndMoveParent, moveParent, removeName(true), stopped,
  }

  action preservesReplacementStep = match s.phase {
    | Inspecting => openStage
    | Draft => discardDraft(true)
    | Marker => if (s.path == Owned) replaceStage else unlinkMarker(true)
    | Removal => authorizeRemoval(true)
    | Removing => removeName(true)
    | Finished => stopped
  }

  action parentReplacementWith(bindParent: bool): bool = match s.phase {
    | Inspecting => openStage
    | Draft => discardDraft(true)
    | Marker => unlinkMarker(true)
    | Removal => authorizeRemoval(true)
    | Removing => if (s.parentMoved) removeName(bindParent) else moveParent
    | Finished => stopped
  }

  action preservesReplacementParentStep = parentReplacementWith(true)
  action reopensReplacementParentStep = parentReplacementWith(false)

  action reportsOriginalCollisionStep = match s.phase {
    | Inspecting => if (s.collision) openStage else collideAndMoveParent
    | Draft => discardDraft(true)
    | Marker => unlinkMarker(true)
    | Removal => authorizeRemoval(true)
    | Removing => removeName(true)
    | Finished => stopped
  }

  val Safety = all {
    s.unlinkedMarker != Foreign,
    s.authorizedRemoval != Foreign,
    not(s.removedFromReplacementParent),
    s.removed == Foreign implies s.path == Foreign,
    s.unlinkedMarker == Owned implies not(s.hasDraft),
    (s.collision and s.phase == Finished and s.path == Owned and not(s.draftBusy))
      implies (not(s.hasDraft) and s.removed == Owned and s.outcome == PublicationCollision),
  }
}
