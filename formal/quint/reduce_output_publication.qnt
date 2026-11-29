module ReduceOutputPublicationSpec {
  const IGNORE_STOP: bool
  type File = Absent | Existing | Written
  type Stop = NoStop | Deadline | Interrupted
  type Phase = Initial | Ready | Admitted | Copied | Verified | Finished |
    AdmissionFailed | CopyFailed | Conflict | PostcheckFailed | SpoolCleanupFailed | Stopped
  type Output = { phase: Phase, destination: File, staged: bool, spool: bool, recorded: bool, stop: Stop }

  var s: Output

  action init = s' = { phase: Initial, destination: Absent, staged: false,
    spool: true, recorded: false, stop: NoStop }

  action prepare(existing: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Ready, destination: if (existing) Existing else Absent },
  }

  action admit(passed: bool): bool = all {
    s.phase == Ready,
    s' = { ...s, phase: if (passed) Admitted else AdmissionFailed },
  }

  action copy = all {
    s.phase == Admitted,
    s' = if (s.destination == Existing) { ...s, phase: Conflict }
      else { ...s, phase: Copied, staged: true },
  }

  action failCopy = all {
    s.phase == Admitted and s.destination == Absent,
    s' = { ...s, phase: CopyFailed },
  }

  action competingFile = all {
    s.phase == Copied and s.destination == Absent,
    s' = { ...s, destination: Existing },
  }

  action postcheck(passed: bool, retainRejected: bool): bool = all {
    s.phase == Copied,
    s' = if (not(passed)) { ...s, phase: PostcheckFailed, staged: false,
        destination: if (retainRejected) Written else s.destination }
      else if (s.destination == Existing) { ...s, phase: Conflict, staged: false }
      else { ...s, phase: Verified, staged: false, destination: Written, recorded: true },
  }

  action releaseSpool(passed: bool): bool = all {
    s.phase == Verified,
    s' = { ...s, phase: if (passed) Finished else SpoolCleanupFailed, spool: not(passed) },
  }

  action observeStop(stop: Stop): bool = all {
    s.phase == Ready or s.phase == Copied,
    s' = if (IGNORE_STOP) { ...s, stop: stop }
      else { ...s, phase: Stopped, stop: stop, staged: false },
  }

  action step = any {
    prepare(false), prepare(true), admit(false), admit(true), copy, failCopy, competingFile,
    postcheck(false, false), postcheck(true, false), releaseSpool(false), releaseSpool(true),
    observeStop(Deadline), observeStop(Interrupted),
  }

  action scenario(existing: bool, admitted: bool, measured: bool, removed: bool, broken: bool): bool =
    match s.phase {
      | Initial => prepare(existing)
      | Ready => admit(admitted)
      | Admitted => copy
      | Copied => postcheck(measured, broken)
      | _ => releaseSpool(removed)
    }

  action finishedStep = scenario(false, true, true, true, false)
  action admissionDeniedStep = scenario(false, false, true, true, false)
  action collisionStep = scenario(true, true, true, true, false)
  action postcheckFailedStep = scenario(false, true, false, true, false)
  action spoolCleanupFailedStep = scenario(false, true, true, false, false)
  action keepRejectedStep = scenario(false, true, false, true, true)

  action copyFailedStep = match s.phase {
    | Initial => prepare(false)
    | Ready => admit(true)
    | _ => failCopy
  }
  action lateCollisionStep = match s.phase {
    | Initial => prepare(false)
    | Ready => admit(true)
    | Admitted => copy
    | Copied => if (s.destination == Absent) competingFile else postcheck(true, false)
    | _ => s' = s
  }

  action stoppedSample(afterCopy: bool, stop: Stop): bool = match s.phase {
    | Initial => prepare(false)
    | Ready => if (afterCopy) admit(true) else observeStop(stop)
    | Admitted => copy
    | _ => observeStop(stop)
  }

  action admissionDeadlineStep = stoppedSample(false, Deadline)
  action postcopyDeadlineStep = stoppedSample(true, Deadline)
  action admissionInterruptStep = stoppedSample(false, Interrupted)
  action postcopyInterruptStep = stoppedSample(true, Interrupted)

  val Safety = all {
    s.recorded == Set(Verified, Finished, SpoolCleanupFailed).contains(s.phase),
    s.recorded == (s.destination == Written),
    s.staged == (s.phase == Copied),
    s.spool == (s.phase != Finished),
    (s.phase == Conflict) implies (s.destination == Existing),
    (s.stop != NoStop) implies (s.phase == Stopped and s.spool and not(s.recorded) and s.destination != Written),
  }
}

module ReduceOutputPublication { import ReduceOutputPublicationSpec(IGNORE_STOP=false).* }
module ReduceOutputPublicationWaitsAfterStop { import ReduceOutputPublicationSpec(IGNORE_STOP=true).* }
