module ReduceOutputDirectoryModel {
  const INLINE_SHUTDOWN_DISCARD: bool

  type Phase = Waiting | Staging | Ready | Expired | Published | Bound | Collision | Stopped
  type Entry = Absent | Owned | Foreign
  type Stop = NoStop | Deadline | Interrupted | Abandoned
  type Discarder = NoDiscard | BlockingWorker | FormerWaiter
  type State = { phase: Phase, stop: Stop, stage: bool, created: bool,
    destination: Entry, authority: Entry, written: Entry,
    runtimeStopped: bool, discardThread: Discarder }

  var s: State

  action init = s' = { phase: Waiting, stop: NoStop, stage: false, created: false,
    destination: Absent, authority: Absent, written: Absent,
    runtimeStopped: false, discardThread: NoDiscard }

  action start = all {
    s.phase == Waiting,
    s' = { ...s, phase: Staging },
  }

  action ready = all {
    s.phase == Staging,
    s' = { ...s, phase: Ready, stage: true },
  }

  action stop(reason: Stop, wait: bool): bool = all {
    s.phase.in(Set(Staging, Ready)),
    s' = { ...s, stop: reason, phase: if (wait) s.phase else Stopped },
  }

  action abandon(shutdown: bool): bool = all {
    s.phase.in(Set(Waiting, Staging, Ready, Expired)),
    s' = { ...s, phase: Stopped, stop: Abandoned, runtimeStopped: shutdown },
  }

  action expireReady = all {
    s.phase == Ready,
    s' = { ...s, phase: Expired, stage: false, discardThread: BlockingWorker },
  }

  action observeExpired = all {
    s.phase == Expired,
    s' = { ...s, phase: Stopped, stop: Deadline },
  }

  action discard = all {
    s.phase.in(Set(Stopped, Collision)) and s.stage,
    s' = { ...s, stage: false,
      discardThread: if (s.runtimeStopped and INLINE_SHUTDOWN_DISCARD)
        FormerWaiter else BlockingWorker },
  }

  action putForeign = all {
    s.destination != Foreign,
    s.phase.in(Set(Staging, Ready, Published, Bound)),
    s' = { ...s, destination: Foreign },
  }

  action publish = all {
    s.phase == Ready,
    s' = if (s.destination == Absent)
      { ...s, phase: Published, destination: Owned, created: true, stage: false }
    else { ...s, phase: Collision },
  }

  action bind(reopen: bool): bool = all {
    s.phase == Published,
    s' = { ...s, phase: Bound, authority: if (reopen) s.destination else Owned },
  }

  action write = all {
    s.phase == Bound and s.written == Absent,
    s' = { ...s, written: s.authority },
  }

  action step = any { start, ready, stop(Deadline, false), stop(Interrupted, false),
    abandon(false), abandon(true), expireReady, observeExpired, discard, putForeign, publish,
    bind(false), write }

  action stopDuringSetup(reason: Stop, beforeReady: bool, wait: bool): bool =
    match s.phase {
      | Waiting => start
      | Staging => if (beforeReady) stop(reason, wait) else ready
      | Ready => stop(reason, wait)
      | _ => if (s.stage) discard else s' = s
    }

  action heldDeadlineStep = stopDuringSetup(Deadline, true, false)
  action readyInterruptStep = stopDuringSetup(Interrupted, false, false)
  action waitForDirectoryStep = stopDuringSetup(Deadline, true, true)

  action droppedQueuedStep = if (s.phase == Waiting) abandon(false) else s' = s

  action droppedReadyShutdownStep = match s.phase {
    | Waiting => start
    | Staging => ready
    | Ready => abandon(true)
    | _ => if (s.stage) discard else s' = s
  }

  action parkedDeadlineStep = match s.phase {
    | Waiting => start
    | Staging => ready
    | Ready => expireReady
    | Expired => observeExpired
    | _ => s' = s
  }

  action replaceDuringHandoff(reopen: bool): bool = match s.phase {
    | Waiting => start
    | Staging => ready
    | Ready => publish
    | Published => if (s.destination == Owned) putForeign else bind(reopen)
    | _ => if (s.written == Absent) write else s' = s
  }

  action replacementStep = replaceDuringHandoff(false)
  action reopenOutputStep = replaceDuringHandoff(true)

  action collisionStep = match s.phase {
    | Waiting => start
    | Staging => ready
    | Ready => if (s.destination == Absent) putForeign else publish
    | Collision => if (s.stage) discard else s' = s
    | _ => s' = s
  }

  val Safety = all {
    s.stop != NoStop implies (s.phase == Stopped and not(s.created) and s.authority == Absent),
    s.discardThread != FormerWaiter,
    s.discardThread != NoDiscard implies (not(s.created) and s.authority == Absent),
    s.phase == Expired implies (not(s.stage) and s.discardThread == BlockingWorker),
    s.phase == Collision implies (not(s.created) and s.destination == Foreign),
    s.phase == Bound implies (s.created and s.authority == Owned),
    s.written != Absent implies (s.created and s.written == Owned),
  }
}

module ReduceOutputDirectory {
  import ReduceOutputDirectoryModel(INLINE_SHUTDOWN_DISCARD=false).*
}

module ReduceOutputDirectoryInlineCleanup {
  import ReduceOutputDirectoryModel(INLINE_SHUTDOWN_DISCARD=true).*
}
