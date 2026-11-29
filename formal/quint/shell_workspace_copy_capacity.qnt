module ShellWorkspaceCopyCapacity {
  type Phase = Initial | Snapshot | FirstPending | SecondDecided | Complete | Stopped
  type Input = { execution: int, delivery: int, lateDelivery: int, bytes: int }
  type Capacity = { input: Input, phase: Phase, limit: int, visible: int, pending: int,
    snapshot: bool, first: bool, second: bool }

  var s: Capacity

  action init = s' = { input: { execution: 0, delivery: 0, lateDelivery: 0, bytes: 0 },
    phase: Initial, limit: 100, visible: 0, pending: 0, snapshot: false, first: false, second: false }

  action scenario(input: Input, ignorePending: bool): bool = match s.phase {
    | Initial => {
      val owned = input.execution + input.delivery
      val admitted = owned + 3 * input.bytes < s.limit
      s' = { ...s, input: input, phase: if (admitted) Snapshot else Stopped,
        visible: owned + (if (admitted) input.bytes else 0), snapshot: admitted }
    }
    | Snapshot => {
      val visible = s.visible + s.input.lateDelivery
      val admitted = visible + s.input.bytes < s.limit
      s' = { ...s, visible: visible, first: admitted,
        pending: if (admitted) s.input.bytes else 0,
        phase: if (admitted) FirstPending else Stopped }
    }
    | FirstPending => {
      val reserved = if (ignorePending) 0 else s.pending
      val admitted = s.visible + reserved + s.input.bytes < s.limit
      s' = { ...s, phase: SecondDecided, second: admitted,
        pending: s.pending + (if (admitted) s.input.bytes else 0) }
    }
    | SecondDecided => s' = { ...s, phase: Complete, visible: s.visible + s.pending, pending: 0 }
    | _ => all { s.phase == Initial, s' = s }
  }

  action fitsStep = scenario({ execution: 10, delivery: 10, lateDelivery: 0, bytes: 20 }, false)
  action deliveryBoundaryStep = scenario({ execution: 10, delivery: 30, lateDelivery: 0, bytes: 20 }, false)
  action lateRejectsFirstStep = scenario({ execution: 10, delivery: 10, lateDelivery: 40, bytes: 20 }, false)
  action pendingBlocksSecondStep = scenario({ execution: 10, delivery: 10, lateDelivery: 25, bytes: 20 }, false)
  action zeroByteCopyStep = scenario({ execution: 40, delivery: 30, lateDelivery: 0, bytes: 0 }, false)
  action ignoresPendingStep = scenario({ execution: 10, delivery: 10, lateDelivery: 25, bytes: 20 }, true)

  action step = any { fitsStep, deliveryBoundaryStep, lateRejectsFirstStep,
    pendingBlocksSecondStep, zeroByteCopyStep }

  val Safety = all {
    s.visible + s.pending < s.limit,
    s.snapshot implies s.input.execution + s.input.delivery + 3 * s.input.bytes < s.limit,
    s.first implies s.snapshot,
    s.second implies s.first,
    s.phase == Complete implies s.pending == 0,
  }
}
