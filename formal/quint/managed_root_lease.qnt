// One Unix ManagedRunRoot, up to two ManagedChild borrowers and a possible
// transfer to CleanupCapabilities. A fork copy can outlive all three.
// Assumes successful unlock and normal drops. Crashes, Windows handle
// replacement and janitor retries are outside this model.
module ManagedLeaseModel {
  const EXPLICIT_UNLOCK: bool
  type Holder = Root | Cleanup | Released
  type State = { holder: Holder, children: int, inherited: bool, locked: bool }
  var s: State

  action init = s' = { holder: Root, children: 0, inherited: false, locked: true }
  action borrow = all {
    s.holder == Root and s.children < 2,
    s' = { ...s, children: s.children + 1 },
  }
  action inherit = all {
    s.locked and not(s.inherited),
    s' = { ...s, inherited: true },
  }
  action transfer = all {
    s.holder == Root and s.children == 0,
    s' = { ...s, holder: Cleanup },
  }
  pure def release(before: State, last: bool): bool =
    before.locked and (not(last) or (before.inherited and not(EXPLICIT_UNLOCK)))

  action dropHolder(early: bool): bool = all {
    s.holder != Released,
    s' = { ...s, holder: Released, locked: release(s, early or s.children == 0) },
  }
  action dropChild = all {
    s.children > 0,
    s' = { ...s, children: s.children - 1,
      locked: release(s, s.children == 1 and s.holder == Released) },
  }
  action step = any { borrow, inherit, transfer, dropHolder(false), dropChild, s' = s }

  action family(rootFirst: bool, early: bool): bool = match s.holder {
    | Root => if (not(s.inherited)) {
        if (s.children == 0) borrow else inherit
      } else if (rootFirst or s.children == 0) dropHolder(early)
      else dropChild
    | Released => if (s.children > 0) dropChild else s' = s
    | Cleanup => s' = s
  }

  action ownerFirstStep = family(true, false)
  action childFirstStep = family(false, false)
  action earlyUnlockStep = family(true, true)

  val Safety = all {
    s.locked == (s.holder != Released or s.children > 0),
    s.holder == Cleanup implies s.children == 0,
  }
  val shared = s.children == 2
  val inherited = s.inherited
  val transferred = s.holder == Cleanup
  val childOnly = s.holder == Released and s.children > 0
  val finished = s.holder == Released and s.children == 0 and s.inherited
}

module ManagedRootLease {
  import ManagedLeaseModel(EXPLICIT_UNLOCK = true).*
}

module ManagedCloseOnly {
  import ManagedLeaseModel(EXPLICIT_UNLOCK = false).*
}
