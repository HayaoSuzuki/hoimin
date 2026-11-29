module CleanupDiskStop {
  type Stage = Initial | Cleaning | Sampled | Reported | Finished
  type Reason = NoStop | OwnedProjection | MeasuredReserve
  type Sample = NoSample | ThresholdReached | ReadFailed
  type Case = { earlier: Reason, duringCleanup: Sample, afterReport: bool }
  type State = { stage: Stage, input: Case, stop: Reason, cleanupId: int,
    cleanupIssued: int, cleanupAccepted: int, exitCode: int, lateIgnored: bool }
  var s: State

  action init = s' = { stage: Initial,
    input: { earlier: NoStop, duringCleanup: NoSample, afterReport: false }, stop: NoStop,
    cleanupId: 0, cleanupIssued: 0, cleanupAccepted: 0, exitCode: 0, lateIgnored: false }

  action scenario(input: Case, ignoresSample: bool): bool = match s.stage {
    | Initial => s' = { ...s, stage: Cleaning, input: input, stop: input.earlier,
      cleanupId: 7, cleanupIssued: 1 }
    | Cleaning => s' = { ...s, stage: Sampled,
      stop: if (s.input.duringCleanup == ThresholdReached and s.stop == NoStop and not(ignoresSample)) MeasuredReserve else s.stop }
    | Sampled => s' = { ...s, stage: Reported, cleanupAccepted: 1,
      exitCode: if (s.stop == NoStop) 0 else 2 }
    | Reported => s' = { ...s, stage: Finished, lateIgnored: s.input.afterReport }
    | _ => all { s.stage == Initial, s' = s }
  }

  pure val ordinary = { earlier: NoStop, duringCleanup: NoSample, afterReport: false }
  action onTimeStep = scenario({ ...ordinary, duringCleanup: ThresholdReached }, false)
  action existingPrimaryStep = scenario({ ...ordinary, earlier: OwnedProjection, duringCleanup: ThresholdReached }, false)
  action afterReportStep = scenario({ ...ordinary, afterReport: true }, false)
  action samplingFailedStep = scenario({ ...ordinary, duringCleanup: ReadFailed }, false)
  action healthyStep = scenario(ordinary, false)
  action discardsCleanupSampleStep = scenario({ ...ordinary, duringCleanup: ThresholdReached }, true)

  action step = any { onTimeStep, existingPrimaryStep, afterReportStep, samplingFailedStep, healthyStep }

  val Safety = all {
    s.stage != Initial implies (s.cleanupId == 7 and s.cleanupIssued == 1),
    s.cleanupAccepted <= s.cleanupIssued,
    s.input.earlier == OwnedProjection implies s.stop == OwnedProjection,
    s.stage == Finished implies s.lateIgnored == s.input.afterReport,
    (s.stage == Reported or s.stage == Finished) implies all {
      s.cleanupAccepted == 1,
      s.exitCode == (if (s.input.duringCleanup == ThresholdReached or s.input.earlier != NoStop) 2 else 0),
      (s.input.duringCleanup == ThresholdReached and s.input.earlier == NoStop) implies s.stop == MeasuredReserve,
    },
  }
}
