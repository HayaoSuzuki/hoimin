module ReduceSetupReport {
  type RootEvidence = Absent | Retained | Unknown
  type Phase = Initial | Stopped | Admitted | Writing | Written | Published | Suppressed
  type DeliveryStop = None | Deadline | Interrupted
  type Report = { phase: Phase, roots: RootEvidence, primary: int, exit: int,
    existing: bool, created: bool, fitsBefore: bool, fitsAfter: bool, deliveryStop: DeliveryStop }

  var s: Report

  action init = s' = { phase: Initial, roots: Unknown, primary: 0, exit: 0,
    existing: false, created: false, fitsBefore: false, fitsAfter: false, deliveryStop: None }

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
    s' = { ...s, phase: if (s.existing) Suppressed else Writing },
  }

  action finishWrite = all {
    s.phase == Writing,
    s' = { ...s, phase: Written },
  }

  action postcheck(fits: bool): bool = all {
    s.phase == Written,
    s' = { ...s, phase: if (fits) Published else Suppressed, created: fits, fitsAfter: fits },
  }

  action stopDelivery(reason: DeliveryStop, ignore: bool): bool = all {
    s.phase.in(Set(Stopped, Admitted, Writing, Written)),
    s' = { ...s, deliveryStop: reason, phase: if (ignore) s.phase else Suppressed },
  }

  action chooseStop = {
    nondet roots = Set(Absent, Retained, Unknown).oneOf()
    nondet primary = Set(3, 4, 130).oneOf()
    nondet existing = Set(false, true).oneOf()
    stop(roots, primary, existing)
  }

  action step = any { chooseStop, admission(true, false), admission(false, false),
    writeReport, finishWrite, postcheck(true), postcheck(false),
    stopDelivery(Deadline, false), stopDelivery(Interrupted, false) }

  action scenario(roots: RootEvidence, primary: int, existing: bool, fits: bool,
      afterWrite: bool, bypass: bool): bool = match s.phase {
    | Initial => stop(roots, primary, existing)
    | Stopped => admission(fits, bypass)
    | Admitted => writeReport
    | Writing => finishWrite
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

  action stoppedDuringWrite(reason: DeliveryStop, primary: int, ignore: bool): bool =
    match s.phase {
      | Initial => stop(Absent, primary, false)
      | Stopped => admission(true, false)
      | Admitted => writeReport
      | Writing => stopDelivery(reason, ignore)
      | _ => s' = s
    }

  action expiredWritingStep = stoppedDuringWrite(Deadline, 4, false)
  action interruptWritingStep = stoppedDuringWrite(Interrupted, 3, false)
  action ignoreCutoffStep = stoppedDuringWrite(Deadline, 4, true)
  action expiredBeforeAdmissionStep = match s.phase {
    | Initial => stop(Absent, 4, false)
    | Stopped => stopDelivery(Deadline, false)
    | _ => s' = s
  }

  val Safety = all {
    s.exit == s.primary,
    s.created implies (s.roots != Unknown and not(s.existing) and s.fitsBefore),
    (s.phase == Published) implies s.fitsAfter,
    s.created == (s.phase == Published),
    s.deliveryStop != None implies (s.phase == Suppressed and not(s.created)),
  }
}
