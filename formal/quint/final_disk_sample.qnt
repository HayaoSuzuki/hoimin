module FinalDiskSample {
  type Stage = Initial | Drained | Measured | Sampled | MonitorSettled | Finished
  type Result = Pending | Clean | Deferred
  type Input = { crossesDuringScan: bool, earlierStop: bool, monitorJoins: bool }
  type State = { stage: Stage, input: Input, exhausted: bool, sampleStopped: bool,
    samples: int, drains: int, stopReported: bool, cleanupRequests: int, result: Result }
  var s: State

  action init = s' = { stage: Initial,
    input: { crossesDuringScan: false, earlierStop: false, monitorJoins: true },
    exhausted: false, sampleStopped: false, samples: 0, drains: 0,
    stopReported: false, cleanupRequests: 0, result: Pending }

  action scenario(input: Input, samplesEarly: bool): bool = match s.stage {
    | Initial => s' = { ...s, stage: Drained, input: input, drains: 1,
      samples: if (samplesEarly) 1 else 0, stopReported: input.earlierStop }
    | Drained => s' = { ...s, stage: Measured, exhausted: s.input.crossesDuringScan }
    | Measured => s' = { ...s, stage: Sampled,
      samples: if (samplesEarly) s.samples else s.samples + 1,
      sampleStopped: not(samplesEarly) and s.exhausted }
    | Sampled => s' = { ...s, stage: MonitorSettled, stopReported: s.stopReported or s.sampleStopped }
    | MonitorSettled => s' = { ...s, stage: Finished,
      cleanupRequests: if (s.input.monitorJoins) 1 else 0,
      result: if (s.input.monitorJoins) Clean else Deferred }
    | _ => all { s.stage == Initial, s' = s }
  }

  pure val normal = { crossesDuringScan: false, earlierStop: false, monitorJoins: true }
  action healthyStep = scenario(normal, false)
  action lateReserveStep = scenario({ ...normal, crossesDuringScan: true }, false)
  action preservesEarlierStep = scenario({ ...normal, earlierStop: true }, false)
  action unjoinedStep = scenario({ ...normal, crossesDuringScan: true, monitorJoins: false }, false)
  action missesLateReserveStep = scenario({ ...normal, crossesDuringScan: true }, true)

  action step = any { healthyStep, lateReserveStep, preservesEarlierStep, unjoinedStep }

  val Safety = all {
    s.samples <= 1,
    s.drains <= 1,
    s.input.earlierStop implies s.stopReported,
    s.stage == Finished implies all {
      s.samples == 1,
      s.stopReported == (s.input.earlierStop or s.input.crossesDuringScan),
      (s.result == Clean) == s.input.monitorJoins,
      (s.cleanupRequests == 1) == (s.result == Clean),
    },
  }
}
