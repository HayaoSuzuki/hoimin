module ShellRootMarkerBudget {
  type Phase = Initial | Refused | Admitted | ExecutionPublished | BothPublished | RolledBack
  type Sample = { executionJson: int, deliveryJson: int, limit: int, free: int, reserve: int, failDelivery: bool }
  type Setup = { phase: Phase, sample: Sample, execution: int, delivery: int }

  var s: Setup

  pure def pair(jsonBytes: int): int = 2 * (jsonBytes + 1)

  pure def fits(sample: Sample, projected: int): bool =
    projected < sample.limit and sample.reserve + projected < sample.free

  pure val basic = { executionJson: 8, deliveryJson: 7, limit: 35, free: 135, reserve: 100, failDelivery: false }

  action init = s' = { phase: Initial, sample: basic, execution: 0, delivery: 0 }

  action scenario(sample: Sample, omitDelivery: bool): bool = match s.phase {
    | Initial => {
      val projected = pair(sample.executionJson) + (if (omitDelivery) 0 else pair(sample.deliveryJson))
      s' = { ...s, sample: sample, phase: if (fits(sample, projected)) Admitted else Refused }
    }
    | Admitted => s' = { ...s, phase: ExecutionPublished, execution: pair(s.sample.executionJson) }
    | ExecutionPublished => s' = if (s.sample.failDelivery) { ...s, phase: RolledBack, execution: 0 }
      else { ...s, phase: BothPublished, delivery: pair(s.sample.deliveryJson) }
    | _ => all { s.phase == Initial, s' = s }
  }

  action admittedStep = scenario(basic, false)
  action singleRootOnlyStep = scenario({ ...basic, limit: 34 }, false)
  action reserveBoundaryStep = scenario({ ...basic, free: 134 }, false)
  action deliveryFailureStep = scenario({ ...basic, failDelivery: true }, false)
  action executionOnlyBudgetStep = scenario({ ...basic, limit: 34 }, true)

  action step = any { admittedStep, singleRootOnlyStep, reserveBoundaryStep, deliveryFailureStep }

  val Safety = all {
    (s.phase == Admitted or s.phase == ExecutionPublished or s.phase == BothPublished) implies
      fits(s.sample, pair(s.sample.executionJson) + pair(s.sample.deliveryJson)),
    (s.phase == Refused or s.phase == RolledBack) implies (s.execution == 0 and s.delivery == 0),
    s.phase == BothPublished implies (s.execution == pair(s.sample.executionJson) and s.delivery == pair(s.sample.deliveryJson)),
  }
}
