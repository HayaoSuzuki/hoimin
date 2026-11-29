module ReducePreparationCapacity {
  type Phase = Initial | SnapshotAdmitted | SnapshotWritten | WorkerWritten | Stopped
  type Preparation = { phase: Phase, limit: int, estimate: int, logical: int,
    metadata: int, output: int, beforeWorker: int, workerOutput: int,
    snapshot: bool, worker: bool, exitCode: int }

  var s: Preparation

  action init = s' = { phase: Initial, limit: 100, estimate: 0, logical: 0,
    metadata: 0, output: 0, beforeWorker: 0, workerOutput: 0,
    snapshot: false, worker: false, exitCode: 0 }

  pure def fits(owned: int, copied: int, limit: int): bool = owned + copied < limit

  action admitSnapshot(metadata: int, output: int, estimate: int, ignoreOwned: bool): bool = {
    val allowed = fits(if (ignoreOwned) 0 else metadata + output, 2 * estimate, s.limit)
    all {
      s.phase == Initial,
      s' = { ...s, metadata: metadata, output: output, estimate: estimate,
        phase: if (allowed) SnapshotAdmitted else Stopped,
        exitCode: if (allowed) 0 else 4 },
    }
  }

  action copySnapshot(logical: int): bool = {
    val allowed = fits(s.metadata + s.output, 2 * logical, s.limit)
    all {
      s.phase == SnapshotAdmitted,
      s' = { ...s, logical: logical, snapshot: allowed,
        phase: if (allowed) SnapshotWritten else Stopped,
        exitCode: if (allowed) 0 else 4 },
    }
  }

  action copyWorker(owned: int, output: int, measured: bool): bool = {
    val allowed = measured and fits(owned + output, s.logical, s.limit)
    all {
      s.phase == SnapshotWritten,
      not(measured) or owned >= s.metadata + s.logical,
      s' = { ...s, beforeWorker: owned, workerOutput: output, worker: allowed,
        phase: if (allowed) WorkerWritten else Stopped,
        exitCode: if (allowed) 0 else if (measured) 4 else 3 },
    }
  }

  action scenario(metadata: int, output: int, estimate: int, logical: int,
      ownedBeforeWorker: int, outputBeforeWorker: int, measured: bool, ignoreOwned: bool): bool =
    match s.phase {
      | Initial => admitSnapshot(metadata, output, estimate, ignoreOwned)
      | SnapshotAdmitted => copySnapshot(logical)
      | _ => copyWorker(ownedBeforeWorker, outputBeforeWorker, measured)
    }

  action fitsStep = scenario(10, 4, 12, 12, 22, 4, true, false)
  action metadataStep = scenario(36, 0, 32, 32, 68, 0, true, false)
  action outputStep = scenario(10, 77, 8, 8, 18, 77, true, false)
  action growsStep = scenario(20, 0, 30, 40, 60, 0, true, false)
  action workerRecheckStep = scenario(25, 0, 15, 15, 40, 45, true, false)
  action samplingFailedStep = scenario(25, 0, 15, 15, 40, 0, false, false)
  action logicalOnlyStep = scenario(36, 0, 32, 32, 68, 0, true, true)

  action step = any { fitsStep, metadataStep, outputStep, growsStep,
    workerRecheckStep, samplingFailedStep }

  val Safety = all {
    (s.phase == SnapshotAdmitted or s.snapshot) implies fits(s.metadata + s.output, 2 * s.estimate, s.limit),
    s.snapshot implies fits(s.metadata + s.output, 2 * s.logical, s.limit),
    s.worker implies (s.snapshot and fits(s.beforeWorker + s.workerOutput, s.logical, s.limit)),
    (s.phase == Stopped) implies (not(s.worker) and Set(3, 4).contains(s.exitCode)),
  }
}
