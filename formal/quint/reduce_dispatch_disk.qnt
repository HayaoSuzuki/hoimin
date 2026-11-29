module ReduceDispatchDisk {
  type Phase = Ready | InitialChecked | Prepared | Rejected | Launched
  type Reading = { owned: int, available: int }
  type Dispatch = { phase: Phase, first: Reading, afterPreparation: Reading, limit: int, reserve: int }

  pure val ownedLimit = 4096
  pure val reserve = 1
  pure val safe = { owned: 0, available: 8192 }
  pure def permits(reading: Reading): bool = reading.owned < ownedLimit and reading.available > reserve

  var s: Dispatch

  action init = s' = { phase: Ready, first: safe, afterPreparation: safe, limit: ownedLimit, reserve: reserve }

  action initial(reading: Reading): bool = all {
    s.phase == Ready,
    s' = { ...s, phase: if (permits(reading)) InitialChecked else Rejected,
      first: reading, afterPreparation: reading },
  }

  action prepare(reading: Reading): bool = all {
    s.phase == InitialChecked,
    s' = { ...s, phase: Prepared, afterPreparation: reading },
  }

  action dispatch(reuseInitial: bool): bool = all {
    s.phase == Prepared,
    s' = { ...s, phase: if (permits(if (reuseInitial) s.first else s.afterPreparation))
      Launched else Rejected },
  }

  action scenario(reading: Reading, reuseInitial: bool): bool =
    if (s.phase == Ready) initial(safe)
    else if (s.phase == InitialChecked) prepare(reading)
    else dispatch(reuseInitial)

  action unchangedStep = scenario(safe, false)
  action growthStep = scenario({ ...safe, owned: 8192 }, false)
  action exactOwnedStep = scenario({ ...safe, owned: ownedLimit }, false)
  action exactReserveStep = scenario({ ...safe, available: reserve }, false)
  action staleSampleStep = scenario({ ...safe, owned: 8192 }, true)

  action step = any { unchangedStep, growthStep, exactOwnedStep, exactReserveStep,
    initial({ ...safe, available: reserve }) }

  val Safety = (s.phase == Launched) implies (permits(s.first) and permits(s.afterPreparation))
}
