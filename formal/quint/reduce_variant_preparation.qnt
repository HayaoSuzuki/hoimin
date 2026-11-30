module ReduceVariantPreparationModel {
  const ADMITS_AFTER_ABANDONMENT: bool

  type Worker = Idle | Rendering | Rendered | Hashing | Hashed | Ready | Invalid | Stopped
  type Decision = Waiting | Accepted | Rejected | Deadline | Interrupted | DiskStopped | Abandoned
  type State = {
    worker: Worker, decision: Decision, now: int, observed: bool,
    signal: bool, disk: bool, submitted: bool, advancedAfterStop: bool,
  }

  pure val deadline = 10
  var s: State

  action init = s' = {
    worker: Idle, decision: Waiting, now: 0, observed: false,
    signal: false, disk: false, submitted: false, advancedAfterStop: false,
  }

  val openWait = s.decision == Waiting and s.now < deadline

  action admit(previous: Worker, admittedWorker: Worker): bool = all {
    s.worker == previous,
    openWait or (ADMITS_AFTER_ABANDONMENT and s.decision == Abandoned
      and s.now < deadline and previous == Rendered),
    s' = { ...s, worker: admittedWorker, advancedAfterStop: not(openWait) },
  }

  action beginRendering = admit(Idle, Rendering)
  action beginHashing = admit(Rendered, Hashing)
  action prepareResult = admit(Hashed, Ready)

  // An admitted operation can finish without the next operation being admitted.
  action finishRendering(valid: bool): bool = all {
    s.worker == Rendering,
    s' = { ...s, worker: if (valid) Rendered else Invalid },
  }

  action finishHashing = all {
    s.worker == Hashing,
    s' = { ...s, worker: Hashed },
  }

  action abandon = all {
    s.decision == Waiting,
    s' = { ...s, decision: Abandoned },
  }

  action clockExpires = all {
    s.decision == Waiting and s.now < deadline,
    s' = { ...s, now: deadline, observed: false },
  }

  action stopAtCheckpoint = all {
    s.worker.in(Set(Idle, Rendered, Hashed)) and not(openWait),
    s' = { ...s, worker: Stopped },
  }

  pure def decide(worker: Worker, at: int, signal: bool, disk: bool): Decision =
    if (at >= deadline) Deadline
    else if (signal) Interrupted
    else if (disk) DiskStopped
    else if (worker == Ready) Accepted
    else if (worker == Invalid) Rejected
    else Waiting

  action observe(at: int, signal: bool, disk: bool, waitForWorker: bool, acceptUnhashed: bool): bool = all {
    s.decision == Waiting,
    s.now <= at,
    val worker = if (acceptUnhashed and s.worker == Hashing) Ready else s.worker
    val decision = if (waitForWorker and s.worker.in(Set(Rendering, Hashing))) Waiting
      else decide(worker, at, signal, disk)
    s' = { ...s, now: at, observed: true, signal: signal, disk: disk, decision: decision },
  }

  // Submission hands an accepted candidate to the separately guarded dispatch.
  action submit = all {
    s.decision == Accepted,
    not(s.submitted),
    s' = { ...s, submitted: true },
  }

  action produce(valid: bool): bool = any {
    beginRendering, finishRendering(valid), beginHashing, finishHashing, prepareResult,
  }

  action step = any {
    produce(true), finishRendering(false), abandon, clockExpires, stopAtCheckpoint, submit,
    observe(3, false, false, false, false), observe(3, true, false, false, false),
    observe(3, false, true, false, false), observe(3, true, true, false, false),
    observe(10, false, false, false, false), observe(10, true, true, false, false),
    observe(11, false, false, false, false),
  }

  action heldWorker(at: int, signal: bool, disk: bool, hashing: bool, waitForWorker: bool): bool =
    if (s.worker == Idle) beginRendering
    else if (hashing and s.worker == Rendering) finishRendering(true)
    else if (hashing and s.worker == Rendered) beginHashing
    else if (s.decision == Waiting) observe(at, signal, disk, waitForWorker, false)
    else if (s.worker == Rendering) finishRendering(true)
    else if (s.worker == Hashing) finishHashing
    else if (s.worker.in(Set(Rendered, Hashed))) stopAtCheckpoint
    else s' = s

  action heldRenderingStep = heldWorker(10, false, false, false, false)
  action heldHashingStep = heldWorker(3, true, false, true, false)
  action heldDiskStep = heldWorker(3, false, true, false, false)
  action waitsForWorkerStep = heldWorker(10, false, false, false, true)

  action resultAt(at: int, signal: bool, disk: bool, valid: bool): bool =
    if (s.worker.in(Set(Idle, Rendering, Rendered, Hashing, Hashed))) produce(valid)
    else if (s.decision == Waiting) observe(at, signal, disk, false, false)
    else if (s.decision == Accepted and not(s.submitted)) submit
    else s' = s

  action acceptedStep = resultAt(3, false, false, true)
  action rejectedStep = resultAt(3, false, false, false)
  action deadlineWinsStep = resultAt(10, true, true, true)
  action interruptWinsStep = resultAt(3, true, true, true)

  action acceptsUnhashedStep =
    if (s.worker != Hashing) produce(true)
    else observe(3, false, false, false, true)

  action droppedQueuedStep =
    if (s.decision == Waiting) abandon
    else if (s.worker == Idle) stopAtCheckpoint
    else s' = s

  action droppedRenderingStep =
    if (s.worker == Idle) beginRendering
    else if (s.decision == Waiting) abandon
    else if (s.worker == Rendering) finishRendering(true)
    else if (s.worker == Rendered) stopAtCheckpoint
    else s' = s

  action droppedReadyStep =
    if (s.worker != Ready) produce(true)
    else if (s.decision == Waiting) abandon
    else s' = s

  action parkedDeadlineStep =
    if (s.worker.in(Set(Idle, Rendering))) produce(true)
    else if (s.worker == Rendered and s.now < deadline) clockExpires
    else if (s.worker == Rendered) stopAtCheckpoint
    else if (s.decision == Waiting) observe(deadline, false, false, false, false)
    else s' = s

  val Safety = all {
    not(s.advancedAfterStop),
    s.observed and s.now >= deadline implies s.decision == Deadline,
    s.observed and s.now < deadline and s.signal implies s.decision == Interrupted,
    s.observed and s.now < deadline and not(s.signal) and s.disk implies s.decision == DiskStopped,
    s.decision == Accepted implies s.worker == Ready,
    s.decision == Rejected implies s.worker == Invalid,
    s.submitted implies s.decision == Accepted,
  }
}

module ReduceVariantPreparation {
  import ReduceVariantPreparationModel(ADMITS_AFTER_ABANDONMENT = false).*
}

module ReduceVariantPreparationLateAdmission {
  import ReduceVariantPreparationModel(ADMITS_AFTER_ABANDONMENT = true).*
}
