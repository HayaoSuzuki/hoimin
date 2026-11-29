module ReduceFinalArtifactRender {
  type Phase = Idle | RenderingDiff | DiffReady | RenderingReport | ReportReady | Done
  type State = { phase: Phase, prior: int, diffError: int, interrupted: int, exit: int,
    existingDiff: bool, sessionDiff: bool, report: bool, rollbackSkipped: bool }

  var s: State

  action init = s' = { phase: Idle, prior: 0, diffError: 0, interrupted: 0, exit: 0,
    existingDiff: false, sessionDiff: false, report: false, rollbackSkipped: false }

  pure def primary(prior: int, diffError: int, reportError: int): int =
    if (prior != 0) prior else if (diffError != 0) diffError else reportError

  action start(prior: int, existingDiff: bool): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: if (existingDiff) RenderingReport else RenderingDiff,
      prior: prior, exit: prior, existingDiff: existingDiff },
  }

  action finishDiff = all {
    s.phase == RenderingDiff,
    s' = { ...s, phase: DiffReady },
  }

  action publishDiff = all {
    s.phase == DiffReady,
    s' = { ...s, phase: RenderingReport, sessionDiff: true },
  }

  action stopDiff(reason: int, wait: bool): bool = all {
    s.phase == RenderingDiff,
    s' = { ...s, interrupted: reason, diffError: reason, exit: primary(s.prior, reason, 0),
      phase: if (wait) RenderingDiff else if (reason == 4) Done else RenderingReport },
  }

  action failDiff = all {
    s.phase == RenderingDiff,
    s' = { ...s, phase: RenderingReport, diffError: 2, exit: primary(s.prior, 2, 0) },
  }

  action finishReport = all {
    s.phase == RenderingReport,
    s' = { ...s, phase: ReportReady },
  }

  action publishReport = all {
    s.phase == ReportReady,
    s' = { ...s, phase: Done, report: true },
  }

  action stopReport(reason: int): bool = all {
    s.phase == RenderingReport,
    s' = { ...s, phase: Done, interrupted: reason, sessionDiff: reason == 4 and s.sessionDiff,
      rollbackSkipped: reason == 4 and s.sessionDiff,
      exit: primary(s.prior, s.diffError, reason) },
  }

  action step = any {
    start(0, false), start(3, false), start(3, true), finishDiff, publishDiff,
    stopDiff(4, false), stopDiff(130, false), failDiff,
    finishReport, publishReport, stopReport(4), stopReport(130),
  }

  action render(diffStop: int, reportStop: int, prior: int, existing: bool, wait: bool): bool =
    match s.phase {
      | Idle => start(prior, existing)
      | RenderingDiff => if (diffStop != 0) stopDiff(diffStop, wait) else finishDiff
      | DiffReady => publishDiff
      | RenderingReport => if (reportStop != 0) stopReport(reportStop) else finishReport
      | ReportReady => publishReport
      | Done => s' = s
    }

  action diffDeadlineStep = render(4, 0, 0, false, false)
  action diffInterruptedStep = render(130, 0, 3, false, false)
  action reportDeadlineStep = render(0, 4, 3, false, false)
  action existingDiffStep = render(0, 130, 0, true, false)
  action completeStep = render(0, 0, 0, false, false)
  action waitForRendererStep = render(4, 0, 0, false, true)

  val Safety = all {
    s.prior != 0 implies s.exit == s.prior,
    s.existingDiff implies not(s.sessionDiff),
    s.diffError != 0 implies (s.phase != RenderingDiff and not(s.sessionDiff)),
    s.interrupted == 4 implies (s.phase == Done and not(s.report)),
    (s.phase == Done and not(s.report) and s.sessionDiff) implies s.rollbackSkipped,
    s.rollbackSkipped implies (s.interrupted == 4 and not(s.report)),
  }
}
