module CgroupMemberTraversal {
  type Phase = New | Walking | Done
  type Event = Root | Child | Entry | Expanded | Symlink
  type Outcome = Pending | Complete | TimedOut | InvalidEntry
  type State = { phase: Phase, schedule: List[Event], limit: int, cursor: int,
    discovered: List[int], visited: List[int], pending: int, expanded: int, outcome: Outcome }
  var s: State

  pure val twoChildren = [Root, Child, Entry, Child, Expanded, Expanded, Expanded]
  pure val invalidChild = [Root, Child, Expanded, Symlink]

  action init = s' = { phase: New, schedule: [], limit: 0, cursor: 0,
    discovered: [], visited: [], pending: 0, expanded: 0, outcome: Pending }

  action start(schedule: List[Event], limit: int): bool = all {
    s.phase == New,
    s' = { ...s, phase: Walking, schedule: schedule, limit: limit },
  }

  pure def discover(current: State, legacy: bool): State = {
    ...current, pending: current.pending + 1,
    discovered: current.discovered.append(current.cursor),
    visited: if (legacy) current.visited else current.visited.append(current.cursor),
  }

  action advance(legacy: bool): bool = all {
    s.phase == Walking,
    s' = if (s.cursor == s.schedule.length()) {
      ...s, phase: Done, outcome: Complete,
      visited: if (legacy) s.discovered else s.visited
    } else if (s.cursor == s.limit) { ...s, phase: Done, outcome: TimedOut }
    else {
      val event = s.schedule.nth(s.cursor)
      val advanced = { ...s, cursor: s.cursor + 1 }
      match event {
        | Root => discover(advanced, legacy)
        | Child => discover(advanced, legacy)
        | Entry => advanced
        | Expanded => { ...advanced, pending: s.pending - 1, expanded: s.expanded + 1 }
        | Symlink => { ...advanced, phase: Done, outcome: InvalidEntry }
      }
    },
  }

  action scenario(schedule: List[Event], limit: int, legacy: bool): bool =
    if (s.phase == New) start(schedule, limit)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action completeStep = scenario(twoChildren, 8, false)
  action beforeRootStep = scenario(twoChildren, 0, false)
  action afterRootStep = scenario(twoChildren, 1, false)
  action invalidEntryStep = scenario(invalidChild, 8, false)
  action legacyStep = scenario(twoChildren, 1, true)

  action step = any {
    all {
      nondet schedule = Set(twoChildren, invalidChild).oneOf()
      nondet limit = Set(0, 1, 2, 4, 8).oneOf()
      start(schedule, limit),
    },
    advance(false),
  }

  val Safety = all {
    s.cursor <= s.limit,
    s.pending >= 0,
    s.pending + s.expanded == s.discovered.length(),
    s.phase == Done implies s.visited == s.discovered,
    s.outcome == Complete implies s.pending == 0,
  }
}
