module ReducePreflightFailure {
  type Failure = OwnedLimit | CopyLimit | WorkspaceIo
  type Phase = Initial | Stopped | Finished
  type Setup = { phase: Phase, failure: Failure, capacity: bool, exit: int, reported: bool }

  var s: Setup

  action init = s' = { phase: Initial, failure: WorkspaceIo, capacity: false, exit: 0, reported: false }

  pure def exitCode(failure: Failure): int = if (failure == WorkspaceIo) 3 else 4

  action stop(failure: Failure, capacity: bool, infrastructureOnly: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Stopped, failure: failure, capacity: capacity,
      exit: if (infrastructureOnly) 3 else exitCode(failure) },
  }

  action report = all {
    s.phase == Stopped,
    s' = { ...s, phase: Finished, reported: s.capacity },
  }

  action scenario(failure: Failure, capacity: bool, infrastructureOnly: bool): bool =
    if (s.phase == Initial) stop(failure, capacity, infrastructureOnly) else report

  action ownedStep = scenario(OwnedLimit, true, false)
  action ownedRefusedStep = scenario(OwnedLimit, false, false)
  action copyStep = scenario(CopyLimit, true, false)
  action copyRefusedStep = scenario(CopyLimit, false, false)
  action ioStep = scenario(WorkspaceIo, true, false)
  action collapsesLimitStep = scenario(OwnedLimit, false, true)

  action chooseFailure = {
    nondet failure = Set(OwnedLimit, CopyLimit, WorkspaceIo).oneOf()
    nondet capacity = Set(false, true).oneOf()
    stop(failure, capacity, false)
  }

  action step = any { chooseFailure, report }

  val Safety = (s.phase == Initial or s.exit == exitCode(s.failure)) and
    (s.reported == (s.phase == Finished and s.capacity))
}
