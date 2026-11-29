module ReduceWorkerWriteReserve {
  type Operation = Restore | Edit | Mutation
  type Phase = Initial | Reclaimed | Written | Stopped | Launched
  type Trial = { phase: Phase, operation: Operation, reserve: int, bytes: int, freeBefore: int,
    freeAtWrite: int, measured: bool, written: bool, dispatchFits: bool, stop: int }

  var s: Trial

  action init = s' = { phase: Initial, operation: Restore, reserve: 100, bytes: 15,
    freeBefore: 0, freeAtWrite: 0, measured: false, written: false, dispatchFits: false, stop: 0 }

  pure def fits(reserve: int, bytes: int, free: int): bool = reserve + bytes < free

  action reclaim(operation: Operation, before: int): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Reclaimed, operation: operation, freeBefore: before },
  }

  action writePayload(available: int, measured: bool, ignoreReserve: bool): bool = {
    val permitted = ignoreReserve or (measured and fits(s.reserve, s.bytes, available))
    all {
      s.phase == Reclaimed,
      s' = { ...s, freeAtWrite: available, measured: measured, written: permitted,
        phase: if (permitted) Written else Stopped,
        stop: if (permitted) 0 else if (measured) 4 else 3 },
    }
  }

  action dispatch(admitted: bool): bool = all {
    s.phase == Written,
    s' = { ...s, phase: if (admitted) Launched else Stopped, dispatchFits: admitted,
      stop: if (admitted) 0 else 4 },
  }

  action scenario(operation: Operation, before: int, after: int, measured: bool,
      dispatchFits: bool, ignoreReserve: bool): bool = match s.phase {
    | Initial => reclaim(operation, before)
    | Reclaimed => writePayload(after, measured, ignoreReserve)
    | _ => dispatch(dispatchFits)
  }

  action restoreStep = scenario(Restore, 110, 115, true, true, false)
  action editStep = scenario(Edit, 110, 115, true, true, false)
  action mutationStep = scenario(Mutation, 110, 115, true, true, false)
  action reclaimedStep = scenario(Edit, 110, 116, true, true, false)
  action dispatchDeniedStep = scenario(Mutation, 120, 120, true, false, false)
  action measurementFailedStep = scenario(Restore, 110, 120, false, true, false)
  action unguardedWriteStep = scenario(Edit, 110, 115, true, true, true)

  action step = any { restoreStep, editStep, mutationStep, reclaimedStep, dispatchDeniedStep, measurementFailedStep }

  val Safety = all {
    s.written implies (s.measured and fits(s.reserve, s.bytes, s.freeAtWrite)),
    s.phase == Launched implies (s.written and s.dispatchFits and s.stop == 0),
    (s.phase == Stopped and s.measured and not(s.written)) implies s.stop == 4,
  }
}
