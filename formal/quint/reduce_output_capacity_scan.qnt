module ReduceOutputCapacityScan {
  type Phase = Admission | PostCopy
  type Worker = Idle | Reading | WithinPolicy | Denied | Joined
  type Decision = Waiting | Accepted | Rejected | Deadline | Interrupted | DiskStopped
  type State = {
    phase: Phase, worker: Worker, decision: Decision, now: int,
    signal: bool, disk: bool, staged: bool, advanced: bool, reclaimed: bool,
  }

  var s: State

  pure val cutoff = 10
  action init = s' = {
    phase: Admission, worker: Idle, decision: Waiting, now: 0,
    signal: false, disk: false, staged: false, advanced: false, reclaimed: false,
  }

  action begin(phase: Phase): bool = all {
    s.worker == Idle,
    s' = { ...s, phase: phase, worker: Reading, staged: phase == PostCopy },
  }

  action complete(fits: bool): bool = all {
    s.worker == Reading,
    s' = { ...s, worker: if (fits) WithinPolicy else Denied },
  }

  pure def decide(worker: Worker, at: int, signal: bool, disk: bool): Decision =
    if (at >= cutoff) Deadline
    else if (signal) Interrupted
    else if (disk) DiskStopped
    else if (worker == WithinPolicy) Accepted
    else if (worker == Denied) Rejected
    else Waiting

  action observe(at: int, signal: bool, disk: bool, waitForScan: bool): bool = all {
    s.worker != Idle,
    s.decision == Waiting,
    s.now <= at,
    val decision = if (waitForScan and s.worker == Reading) Waiting else decide(s.worker, at, signal, disk)
    s' = { ...s, decision: decision, now: at, signal: signal, disk: disk },
  }

  // Admission can authorize the copy. Post-copy acceptance can authorize publication
  // after the separate monitor and final stop checks.
  action advance = all {
    s.decision == Accepted,
    not(s.advanced),
    s' = { ...s, advanced: true, staged: false },
  }

  pure def refused(decision: Decision): bool =
    decision.in(Set(Rejected, Deadline, Interrupted, DiskStopped))

  action joinAndDiscard = all {
    refused(s.decision),
    s.worker.in(Set(WithinPolicy, Denied)),
    s' = { ...s, worker: Joined, staged: false },
  }

  action reclaim(allowUnjoined: bool): bool = all {
    refused(s.decision),
    allowUnjoined or s.worker == Joined,
    not(s.reclaimed),
    s' = { ...s, reclaimed: true },
  }

  action step = any {
    begin(Admission), begin(PostCopy), complete(true), complete(false), advance,
    joinAndDiscard, reclaim(false),
    observe(3, false, false, false), observe(3, true, true, false),
    observe(3, false, true, false), observe(10, true, true, false),
    observe(10, false, false, false),
  }

  action stopWhileHeld(phase: Phase, at: int, signal: bool, disk: bool,
      waitForScan: bool, allowUnjoined: bool): bool =
    if (s.worker == Idle) begin(phase)
    else if (s.decision == Waiting) observe(at, signal, disk, waitForScan)
    else if (s.worker == Reading and allowUnjoined) reclaim(true)
    else if (s.worker == Reading) complete(true)
    else if (s.worker != Joined) joinAndDiscard
    else if (not(s.reclaimed)) reclaim(false)
    else s' = s

  action admissionDeadlineStep = stopWhileHeld(Admission, 10, false, false, false, false)
  action admissionInterruptStep = stopWhileHeld(Admission, 3, true, false, false, false)
  action postCopyDeadlineStep = stopWhileHeld(PostCopy, 10, false, false, false, false)
  action postCopyInterruptStep = stopWhileHeld(PostCopy, 3, true, false, false, false)
  action postCopyDiskStep = stopWhileHeld(PostCopy, 3, false, true, false, false)
  action waitsForScanStep = stopWhileHeld(PostCopy, 10, false, false, true, false)
  action reclaimsBeforeJoinStep = stopWhileHeld(PostCopy, 10, false, false, false, true)

  action postCopyResult(fits: bool, at: int): bool =
    if (s.worker == Idle) begin(PostCopy)
    else if (s.worker == Reading) complete(fits)
    else if (s.decision == Waiting) observe(at, false, false, false)
    else if (s.decision == Accepted and not(s.advanced)) advance
    else if (refused(s.decision) and s.worker != Joined) joinAndDiscard
    else s' = s

  action acceptedStep = postCopyResult(true, 3)
  action rejectedStep = postCopyResult(false, 3)
  action expiredResultStep = postCopyResult(true, 10)

  val Safety = all {
    s.now >= cutoff implies s.decision == Deadline,
    s.now < cutoff and s.signal implies s.decision == Interrupted,
    s.now < cutoff and not(s.signal) and s.disk implies s.decision == DiskStopped,
    s.advanced implies (s.decision == Accepted and s.worker == WithinPolicy),
    s.reclaimed implies (refused(s.decision) and s.worker == Joined and not(s.staged)),
  }
}
