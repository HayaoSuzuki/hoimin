module ReduceVariantPreparation {
  type Worker = Idle | Rendering | Hashing | Ready | Invalid
  type Decision = Waiting | Accepted | Rejected | Deadline | Interrupted | DiskStopped
  type State = {
    worker: Worker, decision: Decision, now: int, deadline: int,
    signal: bool, disk: bool, submitted: bool,
  }

  var s: State

  action init = s' = {
    worker: Idle, decision: Waiting, now: 0, deadline: 10,
    signal: false, disk: false, submitted: false,
  }

  action beginRendering = all {
    s.worker == Idle,
    s.decision == Waiting,
    s' = { ...s, worker: Rendering },
  }

  action finishRendering(valid: bool): bool = all {
    s.worker == Rendering,
    s' = { ...s, worker: if (valid) Hashing else Invalid },
  }

  action finishHashing = all {
    s.worker == Hashing,
    s' = { ...s, worker: Ready },
  }

  pure def decide(worker: Worker, at: int, deadline: int, signal: bool, disk: bool): Decision =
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
      else decide(worker, at, s.deadline, signal, disk)
    s' = { ...s, now: at, signal: signal, disk: disk, decision: decision },
  }

  // Submission hands an accepted candidate to the separately guarded dispatch.
  action submit = all {
    s.decision == Accepted,
    not(s.submitted),
    s' = { ...s, submitted: true },
  }

  action step = any {
    beginRendering, finishRendering(true), finishRendering(false), finishHashing, submit,
    observe(3, false, false, false, false), observe(3, true, false, false, false),
    observe(3, false, true, false, false), observe(3, true, true, false, false),
    observe(10, false, false, false, false), observe(10, true, true, false, false),
    observe(11, false, false, false, false),
  }

  action heldWorker(at: int, signal: bool, disk: bool, hashing: bool, waitForWorker: bool): bool =
    if (s.worker == Idle) beginRendering
    else if (hashing and s.worker == Rendering) finishRendering(true)
    else if (s.decision == Waiting) observe(at, signal, disk, waitForWorker, false)
    else if (s.worker == Rendering) finishRendering(true)
    else if (s.worker == Hashing) finishHashing
    else s' = s

  action heldRenderingStep = heldWorker(10, false, false, false, false)
  action heldHashingStep = heldWorker(3, true, false, true, false)
  action heldDiskStep = heldWorker(3, false, true, false, false)
  action waitsForWorkerStep = heldWorker(10, false, false, false, true)

  action resultAt(at: int, signal: bool, disk: bool, valid: bool): bool =
    if (s.worker == Idle) beginRendering
    else if (s.worker == Rendering) finishRendering(valid)
    else if (s.worker == Hashing) finishHashing
    else if (s.decision == Waiting) observe(at, signal, disk, false, false)
    else if (s.decision == Accepted and not(s.submitted)) submit
    else s' = s

  action acceptedStep = resultAt(3, false, false, true)
  action rejectedStep = resultAt(3, false, false, false)
  action deadlineWinsStep = resultAt(10, true, true, true)
  action interruptWinsStep = resultAt(3, true, true, true)

  action acceptsUnhashedStep =
    if (s.worker == Idle) beginRendering
    else if (s.worker == Rendering) finishRendering(true)
    else observe(3, false, false, false, true)

  val Safety = all {
    s.now >= s.deadline implies s.decision == Deadline,
    s.now < s.deadline and s.signal implies s.decision == Interrupted,
    s.now < s.deadline and not(s.signal) and s.disk implies s.decision == DiskStopped,
    s.decision == Accepted implies s.worker == Ready,
    s.decision == Rejected implies s.worker == Invalid,
    s.submitted implies s.decision == Accepted,
  }
}
