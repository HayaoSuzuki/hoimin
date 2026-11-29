module ReduceRootMarkerBudget {
  type Phase = Initial | Admitted | LeaseWritten | Published | Refused
  type Sample = { owned: int, limit: int, available: int, reserve: int,
    jsonBytes: int, measured: bool }
  type State = { phase: Phase, sample: Sample, written: int }

  var s: State

  pure def payload(sample: Sample): int = sample.jsonBytes + 1

  pure def fits(sample: Sample, additional: int): bool =
    sample.measured and sample.owned + additional < sample.limit and
      sample.reserve + additional < sample.available

  action init = s' = { phase: Initial, written: 0,
    sample: { owned: 0, limit: 1, available: 0, reserve: 1, jsonBytes: 0, measured: false } }

  action scenario(sample: Sample, omitNewlines: bool): bool = match s.phase {
    | Initial => {
      val estimate = 2 * (if (omitNewlines) sample.jsonBytes else payload(sample))
      s' = { ...s, sample: sample, phase: if (fits(sample, estimate)) Admitted else Refused }
    }
    | Admitted => s' = { ...s, phase: LeaseWritten, written: payload(s.sample) }
    | LeaseWritten => s' = { ...s, phase: Published, written: s.written + payload(s.sample) }
    | _ => s' = s
  }

  pure val headroom = { owned: 7, limit: 30, available: 123, reserve: 100, jsonBytes: 10, measured: true }
  action admittedStep = scenario(headroom, false)
  action ownedBoundaryStep = scenario({ ...headroom, limit: 29 }, false)
  action reserveBoundaryStep = scenario({ ...headroom, available: 122 }, false)
  action measurementFailedStep = scenario({ ...headroom, measured: false }, false)
  action missingNewlinesStep = scenario({ ...headroom, limit: 29 }, true)

  action step = any { admittedStep, ownedBoundaryStep, reserveBoundaryStep, measurementFailedStep }

  val Safety = all {
    (s.phase.in(Set(Admitted, LeaseWritten, Published))) implies fits(s.sample, 2 * payload(s.sample)),
    s.phase == Refused implies (s.written == 0 and not(fits(s.sample, 2 * payload(s.sample)))),
    s.phase == LeaseWritten implies s.written == payload(s.sample),
    s.phase == Published implies s.written == 2 * payload(s.sample),
  }
}
