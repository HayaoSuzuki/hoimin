module SharedSpoolReservations {
  type Stage = Initial | FirstReserved | SecondReady | SecondReserved | OwnedRefused | ReserveRefused
  type FirstWrite = Pending | Flushed | Abandoned | VisibleWithoutAck | Unused
  type Inputs = { owned: int, limit: int, first: int, second: int, firstWrite: FirstWrite,
    reserve: int, available: int, otherAvailable: int, sameFilesystem: bool }
  type State = { stage: Stage, input: Inputs, pending: int, owned: int, free: int }

  var s: State

  pure val base = { owned: 40, limit: 100, first: 35, second: 35,
    firstWrite: Pending, reserve: 10, available: 200, otherAvailable: 200, sameFilesystem: true }

  action init = s' = { stage: Initial, input: base, pending: 0, owned: 0, free: 0 }

  action scenario(input: Inputs, ignorePending: bool, leakUnused: bool): bool = match s.stage {
    | Initial => s' = { stage: FirstReserved, input: input, pending: input.first,
      owned: input.owned, free: input.available }
    | FirstReserved => {
      val visible = if (Set(Flushed, VisibleWithoutAck).contains(s.input.firstWrite)) s.input.first else 0
      val freeBefore = if (s.input.sameFilesystem) s.input.available else s.input.otherAvailable
      val release = s.input.firstWrite == Flushed or (s.input.firstWrite == Unused and not(leakUnused))
      s' = { ...s, stage: SecondReady, owned: s.owned + visible,
        pending: if (release) 0 else s.pending,
        free: freeBefore - (if (s.input.sameFilesystem) visible else 0) }
    }
    | SecondReady => {
      val ownedProjection = s.owned + s.input.second + (if (ignorePending) 0 else s.pending)
      val pendingOnDestination = if (s.input.sameFilesystem) s.pending else 0
      s' = { ...s, stage:
        if (ownedProjection >= s.input.limit) OwnedRefused
        else if (s.input.reserve + pendingOnDestination + s.input.second >= s.free) ReserveRefused
        else SecondReserved }
    }
    | _ => all { s.stage == Initial, s' = s }
  }

  action pendingStep = scenario(base, false, false)
  action abandonedStep = scenario({ ...base, firstWrite: Abandoned }, false, false)
  action flushedStep = scenario({ ...base, firstWrite: Flushed, second: 20 }, false, false)
  action visibleWithoutAckStep = scenario({ ...base, firstWrite: VisibleWithoutAck, second: 20 }, false, false)
  action unusedOwnedStep = scenario({ ...base, firstWrite: Unused }, false, false)
  action unusedFilesystemStep = scenario({ ...base, firstWrite: Unused, limit: 200, available: 80 },
    false, false)
  action sameFilesystemStep = scenario({ ...base, limit: 200, available: 80 }, false, false)
  action differentFilesystemStep = scenario({ ...base, limit: 200, available: 80,
    otherAvailable: 50, sameFilesystem: false }, false, false)
  action forgetPendingStep = scenario(base, true, false)
  action leakUnusedStep = scenario({ ...base, firstWrite: Unused }, false, true)

  action step = any {
    pendingStep, abandonedStep, flushedStep, visibleWithoutAckStep,
    unusedOwnedStep, unusedFilesystemStep,
    sameFilesystemStep, differentFilesystemStep,
  }

  val Safety = all {
    s.stage == SecondReserved implies (
      s.owned + s.pending + s.input.second < s.input.limit and
      s.input.reserve + s.input.second + (if (s.input.sameFilesystem) s.pending else 0) < s.free),
    (s.stage != Initial and s.stage != FirstReserved) implies
      s.pending == (if (s.input.firstWrite.in(Set(Flushed, Unused))) 0 else s.input.first),
  }
}
