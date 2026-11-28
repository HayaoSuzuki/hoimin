module ReduceOutputPublication {
  type File = Absent | Existing | Written
  type Phase = Initial | Ready | Admitted | Copied | Verified | Finished |
    AdmissionFailed | Conflict | PostcheckFailed | SpoolCleanupFailed
  type Output = { phase: Phase, destination: File, spool: bool, recorded: bool }

  var s: Output

  action init = s' = { phase: Initial, destination: Absent, spool: true, recorded: false }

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
      else { ...s, phase: Copied, destination: Written },
  }

  action postcheck(passed: bool, retainRejected: bool): bool = all {
    s.phase == Copied,
    s' = if (passed) { ...s, phase: Verified, recorded: true }
      else { ...s, phase: PostcheckFailed,
        destination: if (retainRejected) Written else Absent },
  }

  action releaseSpool(passed: bool): bool = all {
    s.phase == Verified,
    s' = { ...s, phase: if (passed) Finished else SpoolCleanupFailed, spool: not(passed) },
  }

  action step = any {
    prepare(false), prepare(true), admit(false), admit(true), copy,
    postcheck(false, false), postcheck(true, false), releaseSpool(false), releaseSpool(true),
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

  val Safety = all {
    s.recorded == Set(Verified, Finished, SpoolCleanupFailed).contains(s.phase),
    (s.recorded or s.phase == Copied) == (s.destination == Written),
    s.spool == (s.phase != Finished),
    (s.phase == Conflict) implies (s.destination == Existing),
  }
}
