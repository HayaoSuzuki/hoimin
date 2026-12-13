module ReleaseStageCleanup {
  type Directory = Owned | Foreign | Missing
  type Phase = Inspecting | Draft | Marker | Removal | Finished
  type State = { phase: Phase, path: Directory, opened: Directory,
    hasDraft: bool, unlinkedMarker: Directory, authorizedRemoval: Directory }

  var s: State

  action init = s' = {
    phase: Inspecting, path: Owned, opened: Missing,
    hasDraft: true, unlinkedMarker: Missing, authorizedRemoval: Missing,
  }

  action replaceStage = all {
    s.phase != Finished and s.path == Owned,
    s' = { ...s, path: Foreign },
  }

  action openStage = all {
    s.phase == Inspecting,
    s' = if (s.path == Owned) { ...s, phase: Draft, opened: s.path }
      else { ...s, phase: Finished },
  }

  action discardDraft = all {
    s.phase == Draft,
    s' = if (s.path == Owned) { ...s, phase: Marker, hasDraft: false }
      else { ...s, phase: Finished },
  }

  action unlinkMarker(bindIdentity: bool): bool = all {
    s.phase == Marker,
    s' = { ...s, phase: Removal, unlinkedMarker: if (bindIdentity) s.opened else s.path },
  }

  action authorizeRemoval(bindIdentity: bool): bool = all {
    s.phase == Removal,
    s' = { ...s, phase: Finished,
      authorizedRemoval: if (not(bindIdentity) or s.path == s.opened) s.path else Missing },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceStage, openStage, discardDraft, unlinkMarker(true), authorizeRemoval(true), stopped,
  }

  action replacementWith(bindIdentity: bool): bool = match s.phase {
    | Inspecting => openStage
    | Draft => discardDraft
    | Marker => if (s.path == Owned) replaceStage else unlinkMarker(bindIdentity)
    | Removal => authorizeRemoval(bindIdentity)
    | Finished => stopped
  }

  action preservesReplacementStep = replacementWith(true)
  action removesReplacementStep = replacementWith(false)

  val Safety = all {
    s.unlinkedMarker != Foreign,
    s.authorizedRemoval != Foreign,
    s.unlinkedMarker == Owned implies not(s.hasDraft),
  }
}
