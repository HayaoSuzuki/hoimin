// The monitor must stop even when the execution root is left for the janitor.
module ReduceShutdownCleanup {
  type Drain = Pending | Quiescent | ReapUnproven | OutputUnproven | BackendFailed
  type Cleanup = Waiting | MonitorUnjoined | Retained | Removed
  type Shutdown = { drain: Drain, monitorJoined: bool, cleanup: Cleanup, readyMarker: bool }

  var s: Shutdown

  action init = s' = { drain: Pending, monitorJoined: false, cleanup: Waiting,
    readyMarker: false }

  action finish(drain: Drain): bool = all {
    s.drain == Pending and drain != Pending,
    s' = { ...s, drain: drain },
  }

  action close(joined: bool, markRegardless: bool): bool = all {
    s.drain != Pending and s.cleanup == Waiting,
    s' = { ...s, monitorJoined: joined,
      cleanup: if (not(joined)) MonitorUnjoined
        else if (s.drain == Quiescent) Removed else Retained,
      readyMarker: joined and (s.drain == Quiescent or markRegardless),
    },
  }

  action chooseDrain = {
    nondet drain = Set(Quiescent, ReapUnproven, OutputUnproven, BackendFailed).oneOf()
    finish(drain)
  }

  action step = any { chooseDrain, close(true, false), close(false, false) }

  action afterDrain(drain: Drain, markRegardless: bool): bool =
    if (s.drain == Pending) finish(drain) else close(true, markRegardless)

  action quiescentStep = afterDrain(Quiescent, false)
  action reapUnprovenStep = afterDrain(ReapUnproven, false)
  action outputUnprovenStep = afterDrain(OutputUnproven, false)
  action backendFailedStep = afterDrain(BackendFailed, false)
  action prematureReadyStep = afterDrain(ReapUnproven, true)

  val Safety = all {
    (s.readyMarker or s.cleanup == Removed) implies (s.drain == Quiescent and s.monitorJoined),
    s.cleanup == Retained implies s.monitorJoined,
  }
}
