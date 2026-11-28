module ReduceSetupReport {
  type RootEvidence = Absent | Retained | Unknown
  type Phase = Initial | Stopped | Admitted | Written | Published | Suppressed
  type Report = { phase: Phase, roots: RootEvidence, primary: int, exit: int,
    existing: bool, created: bool, fitsBefore: bool, fitsAfter: bool }

  var s: Report

  action init = s' = { phase: Initial, roots: Unknown, primary: 0, exit: 0,
    existing: false, created: false, fitsBefore: false, fitsAfter: false }

  action stop(roots: RootEvidence, primary: int, existing: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Stopped, roots: roots, primary: primary, exit: primary, existing: existing },
  }

  action admission(fits: bool, bypass: bool): bool = all {
    s.phase == Stopped,
    s' = { ...s, fitsBefore: fits,
      phase: if (bypass or (s.roots != Unknown and fits)) Admitted else Suppressed },
  }

  action writeReport = all {
    s.phase == Admitted,
    s' = { ...s, phase: if (s.existing) Suppressed else Written, created: not(s.existing) },
  }

  action postcheck(fits: bool): bool = all {
    s.phase == Written,
    s' = { ...s, phase: if (fits) Published else Suppressed, created: fits, fitsAfter: fits },
  }

  action chooseStop = {
    nondet roots = Set(Absent, Retained, Unknown).oneOf()
    nondet primary = Set(3, 4, 130).oneOf()
    nondet existing = Set(false, true).oneOf()
    stop(roots, primary, existing)
  }

  action step = any { chooseStop, admission(true, false), admission(false, false),
    writeReport, postcheck(true), postcheck(false) }

  action scenario(roots: RootEvidence, primary: int, existing: bool, fits: bool,
      afterWrite: bool, bypass: bool): bool = match s.phase {
    | Initial => stop(roots, primary, existing)
    | Stopped => admission(fits, bypass)
    | Admitted => writeReport
    | _ => postcheck(afterWrite)
  }

  action absentStep = scenario(Absent, 3, false, true, true, false)
  action retainedStep = scenario(Retained, 4, false, true, true, false)
  action retainedRefusedStep = scenario(Retained, 3, false, false, true, false)
  action unmeasuredStep = scenario(Unknown, 130, false, true, true, false)
  action refusedStep = scenario(Absent, 4, false, false, true, false)
  action existingStep = scenario(Absent, 130, true, true, true, false)
  action rollbackStep = scenario(Absent, 3, false, true, false, false)
  action unsafeReportStep = scenario(Unknown, 130, false, false, true, true)

  val Safety = all {
    s.exit == s.primary,
    s.created implies (s.roots != Unknown and not(s.existing) and s.fitsBefore),
    (s.phase == Published) implies s.fitsAfter,
    s.created == Set(Written, Published).contains(s.phase),
  }
}
