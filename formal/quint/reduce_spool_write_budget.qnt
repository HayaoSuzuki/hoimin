module ReduceSpoolWriteBudget {
  type Phase = Initial | Ready | Admitted | Written | OwnedLimit | ReserveLimit | MeasureFailed
  type Sample = { capacity: int, retained: int, chunk: int, owned: int, limit: int,
    available: int, reserve: int, measured: bool }
  type State = { phase: Phase, sample: Sample, retained: int }

  var s: State

  pure def growth(sample: Sample): int =
    if (sample.retained + sample.chunk <= sample.capacity) sample.chunk
    else sample.capacity - sample.retained

  pure def decideWrite(sample: Sample): Phase = {
    val additional = growth(sample)
    if (additional == 0) Admitted
    else if (sample.owned + additional >= sample.limit) OwnedLimit
    else if (not(sample.measured)) MeasureFailed
    else if (sample.reserve + additional >= sample.available) ReserveLimit
    else Admitted
  }

  pure val basic = { capacity: 10, retained: 8, chunk: 4, owned: 15, limit: 18,
    available: 103, reserve: 100, measured: true }

  action init = s' = { phase: Initial, sample: basic, retained: basic.retained }

  action scenario(sample: Sample, ignoreBudget: bool): bool = match s.phase {
    | Initial => s' = { phase: Ready, sample: sample, retained: sample.retained }
    | Ready => s' = { ...s, phase: if (ignoreBudget) Admitted else decideWrite(s.sample) }
    | Admitted => s' = { ...s, phase: Written, retained: s.retained + growth(s.sample) }
    | _ => all { s.phase == Initial, s' = s }
  }

  action partialWrapStep = scenario(basic, false)
  action fullRingStep = scenario({ ...basic, retained: 10, available: 100, measured: false }, false)
  action oversizedStep = scenario({ ...basic, retained: 0, chunk: 15,
    owned: 5, available: 111 }, false)
  action ownedBoundaryStep = scenario({ ...basic, limit: 17 }, false)
  action reserveBoundaryStep = scenario({ ...basic, available: 102 }, false)
  action measurementFailedStep = scenario({ ...basic, measured: false }, false)
  action unguardedGrowthStep = scenario({ ...basic, limit: 17 }, true)

  action step = any {
    partialWrapStep, fullRingStep, oversizedStep, ownedBoundaryStep, reserveBoundaryStep,
    measurementFailedStep,
  }

  val Safety = all {
    s.retained <= s.sample.capacity,
    s.phase == Written implies (
      decideWrite(s.sample) == Admitted and s.retained == s.sample.retained + growth(s.sample)),
    s.phase != Written implies s.retained == s.sample.retained,
  }
}
