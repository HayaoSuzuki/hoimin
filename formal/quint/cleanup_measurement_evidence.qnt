module CleanupMeasurementEvidence {
  type Reason = Absent | ReadError | ProjectedRefusal | SizeSample | ReserveSample
  type Phase = Initial | Earlier | FirstSample | Reported
  type Input = { recorded: Reason, first: Reason, later: Reason }
  type State = { phase: Phase, input: Input, primary: Reason, normalized: Reason,
    batchSecondary: Set[Reason], exitCode: int }
  var s: State

  action init = s' = { phase: Initial,
    input: { recorded: Absent, first: Absent, later: Absent },
    primary: Absent, normalized: Absent, batchSecondary: Set(), exitCode: 0 }

  pure def measured(reason: Reason): bool = Set(SizeSample, ReserveSample).contains(reason)

  action scenario(input: Input, trustsAdvisory: bool): bool = match s.phase {
    | Initial => s' = { ...s, phase: Earlier, input: input, primary: input.recorded }
    | Earlier => s' = { ...s, phase: FirstSample, normalized: s.input.first }
    | FirstSample => {
      val normal = if (not(trustsAdvisory) and not(measured(s.input.first)) and measured(s.input.later))
        s.input.later else s.input.first
      val primary = if (s.primary != Absent) s.primary
        else if (measured(normal)) normal else Absent
      s' = { ...s, phase: Reported, primary: primary, normalized: normal,
        batchSecondary: Set(s.input.first, s.input.later).exclude(Set(Absent, normal)),
        exitCode: if (primary == Absent) 0 else 2 }
    }
    | _ => all { s.phase == Initial, s' = s }
  }

  action recoversStep = scenario({ recorded: Absent, first: ReadError, later: ReserveSample }, false)
  action errorOnlyStep = scenario({ recorded: Absent, first: ReadError, later: Absent }, false)
  action existingErrorStep = scenario({ recorded: ReadError, first: ReadError, later: ReserveSample }, false)
  action projectedStep = scenario({ recorded: ProjectedRefusal, first: ReadError, later: SizeSample }, false)
  action twoMeasurementsStep = scenario({ recorded: Absent, first: SizeSample, later: ReserveSample }, false)
  action losesMeasurementStep = scenario({ recorded: Absent, first: ReadError, later: ReserveSample }, true)

  action step = any { recoversStep, errorOnlyStep, existingErrorStep, projectedStep, twoMeasurementsStep }

  val Safety = all {
    s.input.recorded != Absent implies s.primary == s.input.recorded,
    s.phase == Reported implies all {
      (measured(s.input.first) or measured(s.input.later)) implies measured(s.normalized),
      measured(s.input.first) implies s.normalized == s.input.first,
      s.batchSecondary.union(Set(s.normalized)).exclude(Set(Absent)) ==
        Set(s.input.first, s.input.later).exclude(Set(Absent)),
      (s.primary != Absent) == (s.exitCode == 2),
    },
  }
}
