module ReduceOutputDirectory {
  type Phase = Waiting | Staging | Ready | Published | Bound | Collision | Stopped
  type Entry = Absent | Owned | Foreign
  type Stop = NoStop | Deadline | Interrupted
  type State = { phase: Phase, stop: Stop, stage: bool, created: bool,
    destination: Entry, authority: Entry, written: Entry }

  var s: State

  action init = s' = { phase: Waiting, stop: NoStop, stage: false, created: false,
    destination: Absent, authority: Absent, written: Absent }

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

  action discard = all {
    s.phase == Stopped and s.stage,
    s' = { ...s, stage: false },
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
    else { ...s, phase: Collision, stage: false },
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
    discard, putForeign, publish, bind(false), write }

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
    | _ => s' = s
  }

  val Safety = all {
    s.stop != NoStop implies (s.phase == Stopped and not(s.created) and s.authority == Absent),
    s.phase == Collision implies (not(s.created) and s.destination == Foreign),
    s.phase == Bound implies (s.created and s.authority == Owned),
    s.written != Absent implies (s.created and s.written == Owned),
  }
}
