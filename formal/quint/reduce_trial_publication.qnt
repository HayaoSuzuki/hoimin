module ReduceTrialPublication {
  type Worker = Idle | Queued | Preparing | Publishing | Published | Rejected | Skipped | Joined
  type Destination = Absent | Existing | Owned
  type Outcome = Waiting | Success | IoFailure | Expired | Interrupted | Abandoned
  type State = {
    worker: Worker, destination: Destination, outcome: Outcome, now: int,
    signal: bool, recorded: bool, report: bool, rootReclaimed: bool,
  }

  var s: State
  pure val cutoff = 10

  action init = s' = {
    worker: Idle, destination: Absent, outcome: Waiting, now: 0,
    signal: false, recorded: false, report: false, rootReclaimed: false,
  }

  action queue = all {
    s.worker == Idle,
    s' = { ...s, worker: Queued },
  }

  action prepare = all {
    s.worker == Queued,
    s.outcome == Waiting,
    s' = { ...s, worker: Preparing },
  }

  action admit(at: int): bool = all {
    // If preparation does not block, it and admission can be observed together.
    s.worker.in(Set(Queued, Preparing)),
    s.outcome == Waiting,
    s.now <= at,
    at < cutoff,
    s' = { ...s, now: at, worker: Publishing },
  }

  action competingFile = all {
    s.worker.in(Set(Queued, Preparing, Publishing)),
    s.destination == Absent,
    s' = { ...s, destination: Existing },
  }

  action finish = all {
    s.worker == Publishing,
    val ownsName = s.destination == Absent
    s' = { ...s,
      worker: if (ownsName) Published else Rejected,
      destination: if (ownsName) Owned else Existing,
    },
  }

  pure def decide(worker: Worker, at: int, signal: bool): Outcome =
    if (at >= cutoff) Expired
    else if (signal) Interrupted
    else if (worker == Published) Success
    else if (worker == Rejected) IoFailure
    else Waiting

  action observe(at: int, signal: bool, waitsForIo: bool): bool = all {
    s.worker != Idle,
    s.outcome == Waiting,
    s.now <= at,
    val outcome = if (waitsForIo and s.worker == Publishing) Waiting
      else decide(s.worker, at, signal)
    s' = { ...s, now: at, signal: signal, outcome: outcome },
  }

  action skip = all {
    s.worker.in(Set(Queued, Preparing)),
    s.outcome != Waiting,
    s' = { ...s, worker: Skipped },
  }

  action abandon = all {
    s.worker != Idle,
    s.outcome == Waiting,
    s' = { ...s, outcome: Abandoned },
  }

  action join(forgetObservation: bool): bool = all {
    s.worker.in(Set(Published, Rejected, Skipped)),
    s.outcome != Waiting,
    s' = { ...s, worker: Joined, recorded: s.worker == Published and not(forgetObservation) },
  }

  action finalize(ignorePending: bool): bool = all {
    s.outcome != Waiting,
    not(s.report),
    s.worker == Joined or ignorePending,
    s' = { ...s, report: true, rootReclaimed: true },
  }

  action step = any {
    queue, prepare, admit(2), admit(3), finish, competingFile, skip, join(false), finalize(false), abandon,
    observe(3, false, false), observe(3, true, false),
    observe(10, false, false), observe(10, true, false),
  }

  action held(at: int, signal: bool, collision: bool, waitsForIo: bool,
      forgetObservation: bool, ignorePending: bool): bool =
    match s.worker {
      | Idle => queue
      | Queued => admit(2)
      | Publishing =>
        if (s.outcome == Waiting) observe(at, signal, waitsForIo)
        else if (ignorePending) finalize(true)
        else if (collision and s.destination == Absent) competingFile
        else finish
      | Joined => if (s.report) s' = s else finalize(false)
      | _ => join(forgetObservation)
    }

  action heldDeadlineStep = held(10, false, false, false, false, false)
  action heldInterruptStep = held(3, true, false, false, false, false)
  action heldCollisionStep = held(10, false, true, false, false, false)
  action waitsForIoStep = held(10, false, false, true, false, false)
  action forgetsObservationStep = held(10, false, false, false, true, false)
  action finalizesWhileHeldStep = held(10, false, false, false, false, true)

  action stoppedPreparation(at: int, signal: bool, bypassAdmission: bool): bool = match s.worker {
    | Idle => queue
    | Queued => prepare
    | Preparing =>
      if (s.outcome == Waiting) observe(at, signal, false)
      else if (bypassAdmission) s' = { ...s, destination: Owned }
      else skip
    | Skipped => join(false)
    | Joined => if (s.report) s' = s else finalize(false)
    | _ => s' = s
  }

  action preparingDeadlineStep = stoppedPreparation(10, false, false)
  action preparingInterruptStep = stoppedPreparation(3, true, false)
  action publishesAfterPreparationStep = stoppedPreparation(3, true, true)

  action dropped(afterAdmission: bool, ignoresDrop: bool): bool = match s.worker {
    | Idle => queue
    | Queued => if (afterAdmission) admit(2) else prepare
    | Preparing =>
      if (s.outcome == Waiting) abandon
      else if (ignoresDrop) s' = { ...s, destination: Owned }
      else skip
    | Publishing => if (s.outcome == Waiting) abandon else finish
    | Joined => if (s.report) s' = s else finalize(false)
    | _ => join(false)
  }

  action droppedPreparingStep = dropped(false, false)
  action droppedPublishingStep = dropped(true, false)
  action installsAfterDropStep = dropped(false, true)

  action queuedDeadlineStep = match s.worker {
    | Idle => queue
    | Queued => if (s.outcome == Waiting) observe(10, false, false) else skip
    | Skipped => join(false)
    | Joined => if (s.report) s' = s else finalize(false)
    | _ => s' = s
  }

  action timelyStep = match s.worker {
    | Idle => queue
    | Queued => admit(2)
    | Publishing => finish
    | Joined => if (s.report) s' = s else finalize(false)
    | _ => if (s.outcome == Waiting) observe(3, false, false) else join(false)
  }

  val Safety = all {
    s.now >= cutoff implies s.outcome == Expired,
    s.now < cutoff and s.signal implies s.outcome == Interrupted,
    s.worker == Joined implies (s.recorded == (s.destination == Owned)),
    s.worker.in(Set(Queued, Preparing, Skipped)) implies s.destination != Owned,
    s.report or s.rootReclaimed implies (s.worker == Joined),
    s.recorded implies s.destination == Owned,
  }
}
