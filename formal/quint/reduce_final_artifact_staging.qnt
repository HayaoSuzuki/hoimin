module ReduceFinalArtifactStagingModel {
  const INLINE_SHUTDOWN_DISCARD: bool

  type Phase = Idle | Writing | Measuring | Returned | Done
  type Waiter = Attached | DroppedDuringWrite | DroppedDuringMeasurement | DroppedAfterReturn
  type Discarder = NoDiscard | BlockingWorker | FormerWaiter
  type Session = { phase: Phase, prior: int, observedStop: int, exit: int,
    staged: bool, accepted: bool, published: bool, waiter: Waiter,
    runtimeStopped: bool, discardThread: Discarder }
  var s: Session

  action init = s' = { phase: Idle, prior: 0, observedStop: 0, exit: 0,
    staged: false, accepted: false, published: false, waiter: Attached,
    runtimeStopped: false, discardThread: NoDiscard }
  action begin(prior: int): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Writing, prior: prior, exit: prior, staged: true },
  }
  action beginMeasurement(ignoresDrop: bool): bool = all {
    s.phase == Writing,
    s.observedStop == 0,
    s.waiter == Attached or ignoresDrop,
    s' = { ...s, phase: Measuring },
  }
  action completeStage = all {
    s.phase == Measuring,
    s' = { ...s, phase: Returned },
  }
  action dropWait = all {
    s.phase.in(Set(Writing, Measuring, Returned)),
    s.waiter == Attached,
    s' = { ...s, waiter: if (s.phase == Writing) DroppedDuringWrite
        else if (s.phase == Measuring) DroppedDuringMeasurement else DroppedAfterReturn },
  }
  action dropReadyAtShutdown = all {
    s.phase == Returned and s.waiter == Attached,
    s' = { ...s, waiter: DroppedAfterReturn, runtimeStopped: true },
  }
  action discardCancelledWrite = all {
    s.phase == Writing,
    s.waiter == DroppedDuringWrite or s.observedStop != 0,
    s' = { ...s, phase: Done, staged: false, discardThread: BlockingWorker },
  }
  action stop(code: int): bool = all {
    s.phase.in(Set(Writing, Measuring, Returned)),
    s.observedStop == 0,
    s' = { ...s, observedStop: code, exit: if (s.prior == 0) code else s.prior },
  }
  action dispose(allowLate: bool): bool = all {
    s.phase == Returned,
    val accepted = s.observedStop == 0 and s.waiter == Attached
    s' = { ...s, phase: Done, staged: false, accepted: accepted,
      published: accepted or allowLate,
      discardThread: if (accepted) NoDiscard
        else if (s.runtimeStopped and INLINE_SHUTDOWN_DISCARD) FormerWaiter else BlockingWorker },
  }
  action held(prior: int, reason: int, allowLate: bool): bool =
    match s.phase {
      | Idle => begin(prior)
      | Writing => if (s.observedStop != 0) discardCancelledWrite
          else if (reason != 0 and not(allowLate)) stop(reason) else beginMeasurement(false)
      | Measuring => if (reason != 0 and s.observedStop == 0) stop(reason) else completeStage
      | Returned => dispose(allowLate)
      | Done => s' = s
    }

  action deadlineStep = held(0, 4, false)
  action interruptStep = held(0, 130, false)
  action keepsPriorStep = held(130, 4, false)
  action completedStep = held(0, 0, false)
  action latePublicationStep = held(0, 4, true)

  action abandoned(during: Phase, ignoresDrop: bool, shutdown: bool): bool =
    match s.phase {
      | Idle => begin(0)
      | Writing => if (s.waiter == Attached) {
          if (during == Writing) dropWait else beginMeasurement(false)
        } else if (ignoresDrop) beginMeasurement(true) else discardCancelledWrite
      | Measuring => if (during == Measuring and s.waiter == Attached) dropWait else completeStage
      | Returned => if (s.waiter != Attached) dispose(false)
          else if (shutdown) dropReadyAtShutdown else dropWait
      | Done => s' = s
    }

  action droppedWritingStep = abandoned(Writing, false, false)
  action droppedMeasuringStep = abandoned(Measuring, false, false)
  action droppedReturnedStep = abandoned(Returned, false, false)
  action droppedShutdownStep = abandoned(Returned, false, true)
  action measuresAfterDropStep = abandoned(Writing, true, false)

  action step = any {
    all {
      nondet prior = Set(0, 2, 3, 4, 130).oneOf()
      begin(prior)
    },
    beginMeasurement(false), completeStage, stop(4), stop(130), dispose(false), dropWait,
    discardCancelledWrite, dropReadyAtShutdown,
  }

  val Safety = all {
    s.published implies (s.accepted and s.observedStop == 0 and not(s.staged)),
    s.prior != 0 implies s.exit == s.prior,
    (s.prior == 0 and s.observedStop != 0) implies s.exit == s.observedStop,
    s.waiter != Attached implies (not(s.accepted) and not(s.published)),
    s.waiter == DroppedDuringWrite implies not(s.phase.in(Set(Measuring, Returned))),
    s.discardThread != FormerWaiter,
    (s.runtimeStopped and s.phase == Done) implies
      (s.discardThread == BlockingWorker and not(s.staged)),
  }
}

module ReduceFinalArtifactStaging {
  import ReduceFinalArtifactStagingModel(INLINE_SHUTDOWN_DISCARD=false).*
}

module ReduceFinalArtifactStagingInlineShutdown {
  import ReduceFinalArtifactStagingModel(INLINE_SHUTDOWN_DISCARD=true).*
}
