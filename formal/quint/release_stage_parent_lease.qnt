module ReleaseStageParentLease {
  type Parent = Leased | Replacement | NoneSelected
  type Phase = AfterLock | Recovering | ReadyToCreate | Creating | CheckingDraft | Finished
  type State = { phase: Phase, path: Parent, recoveredIn: Parent,
    createdIn: Parent, admitted: bool }

  var s: State

  action init = s' = { phase: AfterLock, path: Leased, recoveredIn: NoneSelected,
    createdIn: NoneSelected, admitted: false }

  action replaceParent = all {
    s.phase != Finished and s.path == Leased,
    s' = { ...s, path: Replacement },
  }

  action checkLease = all {
    s.phase == AfterLock,
    s' = { ...s, phase: if (s.path == Leased) Recovering else Finished },
  }

  action recover(useLease: bool): bool = all {
    s.phase == Recovering,
    s' = { ...s, phase: ReadyToCreate, recoveredIn: if (useLease) Leased else s.path },
  }

  action checkBeforeCreate = all {
    s.phase == ReadyToCreate,
    s' = { ...s, phase: if (s.path == Leased) Creating else Finished },
  }

  action create(useLease: bool): bool = all {
    s.phase == Creating,
    s' = { ...s, phase: CheckingDraft, createdIn: if (useLease) Leased else s.path },
  }

  action admit = all {
    s.phase == CheckingDraft,
    s' = { ...s, phase: Finished, admitted: s.path == Leased and s.createdIn == Leased },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceParent, checkLease, recover(true), checkBeforeCreate, create(true), admit, stopped,
  }

  action replacementDuringRecovery(useLease: bool): bool = match s.phase {
    | AfterLock => checkLease
    | Recovering => if (s.path == Leased) replaceParent else recover(useLease)
    | ReadyToCreate => checkBeforeCreate
    | Creating => create(true)
    | CheckingDraft => admit
    | Finished => stopped
  }

  action usesLockedParentStep = replacementDuringRecovery(true)
  action reopensParentStep = replacementDuringRecovery(false)

  val Safety = all {
    s.recoveredIn != Replacement,
    s.createdIn != Replacement,
    s.admitted implies s.createdIn == Leased and s.path == Leased,
  }
}
