module CleanupReadyCapacity {
  type Phase = Initial | Running | Refused | Ready | Retained
  type Root = { phase: Phase, limit: int, owned: int, slot: int,
    quiescent: bool, slotIntact: bool, lateAllocation: bool, authorized: bool }
  var s: Root

  action init = s' = { phase: Initial, limit: 100, owned: 0, slot: 0,
    quiescent: false, slotIntact: false, lateAllocation: false, authorized: false }

  action scenario(limit: int, quiescent: bool, slotIntact: bool, appendAtCleanup: bool): bool = match s.phase {
    | Initial => {
      val markers = 50
      val slot = if (appendAtCleanup) 0 else 10
      s' = { ...s, limit: limit, quiescent: quiescent, slotIntact: slotIntact, lateAllocation: appendAtCleanup,
        phase: if (markers + slot < limit) Running else Refused,
        owned: if (markers + slot < limit) markers + slot else 0,
        slot: if (markers + slot < limit) slot else 0 }
    }
    | Running => s' = if (s.quiescent and s.slotIntact)
      { ...s, phase: Ready, owned: s.limit - 1 + (if (s.lateAllocation) 10 else 0), authorized: true }
      else { ...s, phase: Retained, owned: s.limit - 1 }
    | _ => all { s.phase == Initial, s' = s }
  }

  action fullWorkspaceStep = scenario(100, true, true, false)
  action startupBoundaryStep = scenario(60, true, true, false)
  action unprovenStep = scenario(100, false, true, false)
  action replacementStep = scenario(100, true, false, false)
  action lateAllocationStep = scenario(100, true, true, true)

  action step = any { fullWorkspaceStep, startupBoundaryStep, unprovenStep, replacementStep }

  val Safety = all {
    s.owned < s.limit,
    s.authorized implies (s.quiescent and s.slotIntact and s.slot > 0 and s.phase == Ready),
    s.phase == Refused implies s.owned == 0,
  }
}
