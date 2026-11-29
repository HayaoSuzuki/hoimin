// The monitor must stop even when the execution root is left for the janitor.
module ReduceShutdownCleanupSpec {
  const EARLY_REMOVAL: bool
  type Drain = Pending | Quiescent | ReapUnproven | OutputUnproven | BackendFailed
  type Cleanup = Waiting | MonitorUnjoined | Retained | Deferred | Removed
  type Shutdown = { drain: Drain, monitorJoined: bool, cleanup: Cleanup, readyMarker: bool,
    childrenPresent: bool, withinBudget: bool }

  var s: Shutdown

  action init = s' = { drain: Pending, monitorJoined: false, cleanup: Waiting,
    readyMarker: false, childrenPresent: true, withinBudget: true }

  action finish(drain: Drain): bool = all {
    s.drain == Pending and drain != Pending,
    s' = { ...s, drain: drain, childrenPresent: not(EARLY_REMOVAL and drain == Quiescent) },
  }

  action close(joined: bool, withinBudget: bool, markRegardless: bool): bool = {
    val authorized = joined and s.drain == Quiescent
    all {
      s.drain != Pending and s.cleanup == Waiting,
      s' = { ...s, monitorJoined: joined, withinBudget: withinBudget,
        cleanup: if (not(joined)) MonitorUnjoined else if (not(authorized)) Retained
          else if (withinBudget) Removed else Deferred,
        readyMarker: authorized or (joined and markRegardless),
        childrenPresent: s.childrenPresent and not(authorized and withinBudget),
      },
    }
  }

  action chooseDrain = {
    nondet drain = Set(Quiescent, ReapUnproven, OutputUnproven, BackendFailed).oneOf()
    finish(drain)
  }

  action step = any { chooseDrain, close(true, true, false), close(true, false, false), close(false, false, false) }

  action afterDrain(drain: Drain, markRegardless: bool): bool =
    if (s.drain == Pending) finish(drain) else close(true, true, markRegardless)

  action quiescentStep = afterDrain(Quiescent, false)
  action reapUnprovenStep = afterDrain(ReapUnproven, false)
  action outputUnprovenStep = afterDrain(OutputUnproven, false)
  action backendFailedStep = afterDrain(BackendFailed, false)
  action heldMonitorStep = if (s.drain == Pending) finish(Quiescent) else close(false, false, false)
  action expiredStep = if (s.drain == Pending) finish(Quiescent) else close(true, false, false)
  action prematureReadyStep = afterDrain(ReapUnproven, true)

  val Safety = all {
    (s.readyMarker or s.cleanup == Removed) implies (s.drain == Quiescent and s.monitorJoined),
    not(s.childrenPresent) implies (s.cleanup == Removed and s.withinBudget),
    s.cleanup == Retained implies s.monitorJoined,
  }
}

module ReduceShutdownCleanup { import ReduceShutdownCleanupSpec(EARLY_REMOVAL=false).* }
module ReduceShutdownEarlyRemoval { import ReduceShutdownCleanupSpec(EARLY_REMOVAL=true).* }
