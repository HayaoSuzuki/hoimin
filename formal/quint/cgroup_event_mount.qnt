module CgroupEventMountSpec {
  const IGNORE_LOCAL_OPTIONS: bool
  type Stage = Fresh | Checked | Started | Rejected
  type Flags = { memoryLocal: bool, pidsLocal: bool }
  type State = { stage: Stage, flags: Flags }
  var s: State

  pure val hierarchical = { memoryLocal: false, pidsLocal: false }
  pure def usable(flags: Flags): bool = not(flags.memoryLocal or flags.pidsLocal)
  action init = s' = { stage: Fresh, flags: hierarchical }
  action inspect(flags: Flags): bool = all {
    s.stage == Fresh,
    s' = { stage: Checked, flags: flags },
  }
  action beginSetup = all {
    s.stage == Checked,
    s' = { ...s, stage: if (IGNORE_LOCAL_OPTIONS or usable(s.flags)) Started else Rejected },
  }
  action hierarchicalStep = any { inspect(hierarchical), beginSetup }
  action localMemoryStep = any { inspect({ ...hierarchical, memoryLocal: true }), beginSetup }
  action localPidsStep = any { inspect({ ...hierarchical, pidsLocal: true }), beginSetup }
  action bothLocalStep = any { inspect({ memoryLocal: true, pidsLocal: true }), beginSetup }
  action step = any {
    all {
      nondet memoryLocal = Bool.oneOf()
      nondet pidsLocal = Bool.oneOf()
      inspect({ memoryLocal: memoryLocal, pidsLocal: pidsLocal }),
    },
    beginSetup,
  }

  val Safety = all {
    s.stage == Started implies usable(s.flags),
    s.stage == Rejected implies not(usable(s.flags)),
  }
}

module CgroupEventMount { import CgroupEventMountSpec(IGNORE_LOCAL_OPTIONS=false).* }
module CgroupEventMountIgnoresLocalOptions { import CgroupEventMountSpec(IGNORE_LOCAL_OPTIONS=true).* }
