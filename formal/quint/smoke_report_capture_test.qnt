module SmokeReportCaptureTest {
  import SmokeReportCapture.* from "./smoke_report_capture"

  run processExitStillWaitsForThePipesTest = init.then(readChunk(Stdout, limit, true))
    .then(observeExit(Success, true)).expect(s.phase == Reading and Safety)

  run exactLimitOnBothPipesSucceedsTest = init
    .then(exitBeforePipeClosureStep).then(exitBeforePipeClosureStep).then(exitBeforePipeClosureStep)
    .then(exitBeforePipeClosureStep).then(exitBeforePipeClosureStep)
    .expect(s.phase == Accepted and s.length.get(Stdout) == limit and s.length.get(Stderr) == limit and Safety)

  run overflowPreservesOnlyThePriorBytesTest = init.then(readChunk(Stderr, 1, true))
    .then(readChunk(Stderr, limit, true)).then(readChunk(Stdout, 1, true))
    .expect(s.phase == Closing and s.failure == Overflow(Stderr) and s.length.get(Stderr) == 1
      and s.length.get(Stdout) == 0 and Safety)

  run timeoutRejectsEvenWithZeroExitTest = init.then(expire).then(observeExit(Success, true))
    .then(closePipe(Stdout)).then(closePipe(Stderr)).expect(s.phase == Rejected and Safety)

  run nonzeroExitCannotEstablishSuccessTest = init.then(closePipe(Stdout)).then(closePipe(Stderr))
    .then(observeExit(Nonzero, true)).expect(s.phase == Rejected and Safety)

  run unboundedCaptureViolatesSafetyTest =
    init.then(capturesUnboundedStep).expect(s.length.get(Stdout) > limit and not(Safety))

  run acceptanceBeforePipeClosureViolatesSafetyTest =
    init.then(acceptsBeforePipesCloseStep).expect(s.phase == Accepted and not(Safety))

  action failedCommand = init.then(readChunk(Stdout, limit, true)).then(readChunk(Stderr, limit, true))
    .then(closePipe(Stdout)).then(closePipe(Stderr)).then(observeExit(Nonzero, true))

  run failedCommandReportsOmittedOutputTest = failedCommand.then(renderFailure(true)).expect(
    s.diagnostic == Rendered({ stdout: preview(limit, diagnosticLimit), stderr: preview(limit, diagnosticLimit) })
      and s.phase == Rejected and Safety)

  run unboundedDiagnosticViolatesSafetyTest = failedCommand.then(renderFailure(false))
    .expect(s.phase == Rejected and not(Safety))

  run oddBudgetAssignsTheExtraUnitToTheTailTest =
    init.expect(preview(7, 3) == { head: 1, tail: 2, omitted: 4 })
}
