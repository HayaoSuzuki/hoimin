module ReduceCopyReserve {
  type Phase = Initial | SnapshotAdmitted | SnapshotWritten | WorkerWritten | Stopped
  type Setup = { phase: Phase, reserve: int, estimate: int, actual: int,
    snapshotFree: int, workerFree: int, snapshot: bool, worker: bool }

  var s: Setup

  action init = s' = { phase: Initial, reserve: 100, estimate: 0, actual: 0,
    snapshotFree: 0, workerFree: 0, snapshot: false, worker: false }

  pure def permits(reserve: int, free: int, bytes: int): bool = reserve + bytes < free

  action admitSnapshot(estimate: int, available: int): bool = all {
    s.phase == Initial,
    s' = { ...s, estimate: estimate, snapshotFree: available,
      phase: if (permits(s.reserve, available, estimate)) SnapshotAdmitted else Stopped },
  }

  action copySnapshot(actual: int): bool = {
    val fits = permits(s.reserve, s.snapshotFree, actual)
    all {
      s.phase == SnapshotAdmitted,
      s' = { ...s, actual: actual, snapshot: fits,
        phase: if (fits) SnapshotWritten else Stopped },
    }
  }

  action copyWorker(available: int, stale: bool): bool = {
    val fits = permits(s.reserve, if (stale) s.snapshotFree else available, s.actual)
    all {
      s.phase == SnapshotWritten,
      s' = { ...s, workerFree: available, worker: fits,
        phase: if (fits) WorkerWritten else Stopped },
    }
  }

  action scenario(estimate: int, actual: int, snapshotFree: int, workerFree: int, stale: bool): bool =
    match s.phase {
      | Initial => admitSnapshot(estimate, snapshotFree)
      | SnapshotAdmitted => copySnapshot(actual)
      | _ => copyWorker(workerFree, stale)
    }

  action admittedStep = scenario(10, 10, 121, 111, false)
  action snapshotBoundaryStep = scenario(10, 10, 110, 120, false)
  action emptyAtReserveStep = scenario(0, 0, 100, 120, false)
  action grewStep = scenario(10, 11, 111, 120, false)
  action workerBoundaryStep = scenario(10, 10, 121, 110, false)
  action staleWorkerStep = scenario(10, 10, 121, 110, true)

  action step = any { admittedStep, snapshotBoundaryStep, emptyAtReserveStep, grewStep, workerBoundaryStep }

  val Safety = all {
    s.snapshot implies (permits(s.reserve, s.snapshotFree, s.estimate) and permits(s.reserve, s.snapshotFree, s.actual)),
    s.worker implies (s.snapshot and permits(s.reserve, s.workerFree, s.actual)),
  }
}
