module ProcessAttachmentCleanupSpec {
  const TREAT_DISPOSAL_AS_CLEANUP: bool
  type Stage = Initial | RootObserved | SupervisorObserved | Finished
  type Cleanup = Cleared | StillActive | BackendError
  type Input = { rootReaped: bool, cleanup: Cleanup, disposed: bool }
  type State = { stage: Stage, input: Input, supervisorCleared: bool,
    cleanupError: bool, allReaped: bool }
  var s: State

  pure val verified = { rootReaped: true, cleanup: Cleared, disposed: true }
  action init = s' = { stage: Initial, input: verified, supervisorCleared: false,
    cleanupError: false, allReaped: false }

  action observeRoot(input: Input): bool = all {
    s.stage == Initial,
    s' = { ...s, stage: RootObserved, input: input },
  }
  action observeCleanup = all {
    s.stage == RootObserved,
    s' = { ...s, stage: SupervisorObserved, supervisorCleared: s.input.cleanup == Cleared,
      cleanupError: s.input.cleanup == BackendError },
  }
  action dispose = all {
    s.stage == SupervisorObserved,
    s' = { ...s, stage: Finished, allReaped:
      s.input.rootReaped and (s.supervisorCleared or TREAT_DISPOSAL_AS_CLEANUP) and s.input.disposed },
  }

  action scenario(input: Input): bool = match s.stage {
    | Initial => observeRoot(input)
    | RootObserved => observeCleanup
    | SupervisorObserved => dispose
    | Finished => all { s.stage == Initial, s' = s }
  }
  action verifiedStep = scenario(verified)
  action cleanupFailedStep = scenario({ ...verified, cleanup: BackendError })
  action supervisorActiveStep = scenario({ ...verified, cleanup: StillActive })
  action rootUnprovenStep = scenario({ ...verified, rootReaped: false })
  action disposalFailedStep = scenario({ ...verified, disposed: false })
  action step = {
    nondet rootReaped = Bool.oneOf()
    nondet cleanup = Set(Cleared, StillActive, BackendError).oneOf()
    nondet disposed = Bool.oneOf()
    scenario({ rootReaped: rootReaped, cleanup: cleanup, disposed: disposed })
  }

  val Safety = all {
    s.allReaped implies (s.stage == Finished and s.supervisorCleared),
    s.stage == Finished implies all {
      s.cleanupError == (s.input.cleanup == BackendError),
      s.allReaped == (s.input.rootReaped and s.input.cleanup == Cleared and s.input.disposed),
    },
  }
}

module ProcessAttachmentCleanup {
  import ProcessAttachmentCleanupSpec(TREAT_DISPOSAL_AS_CLEANUP=false).*
}
module ProcessAttachmentTrustsDisposal {
  import ProcessAttachmentCleanupSpec(TREAT_DISPOSAL_AS_CLEANUP=true).*
}
