module CgroupSubtreeRemoval {
  type Phase = New | Removing | Done
  type State = { phase: Phase, faults: Set[int], cursor: int, remaining: Set[int],
    blocked: Set[int], attempted: List[int], firstError: int }
  var s: State

  pure val postorder = [2, 1, 3, 0]
  pure val nodes = Set(0, 1, 2, 3)
  pure def ancestors(id: int): Set[int] =
    if (id == 2) Set(1, 0) else if (id == 0) Set() else Set(0)

  pure def failedLineage(faults: Set[int]): Set[int] =
    faults.union(faults.fold(Set(), (blocked, id) => blocked.union(ancestors(id))))

  action init = s' = { phase: New, faults: Set(), cursor: 0, remaining: nodes,
    blocked: Set(), attempted: [], firstError: -1 }

  action start(faults: Set[int], absent: Set[int]): bool = all {
    s.phase == New,
    s' = { ...s, phase: Removing, faults: faults, remaining: nodes.exclude(absent) },
  }

  pure def tryRemove(current: State, id: int, legacy: bool): State = {
    val attempted = { ...current, attempted: current.attempted.append(id) }
    if (current.faults.contains(id)) {
      ...attempted,
      blocked: current.blocked.union(ancestors(id)),
      firstError: if (current.firstError == -1) id else current.firstError,
      phase: if (legacy) Done else current.phase,
    } else { ...attempted, remaining: current.remaining.exclude(Set(id)) }
  }

  action advance(legacy: bool): bool = all {
    s.phase == Removing,
    s' = if (s.cursor == postorder.length()) { ...s, phase: Done } else {
      val id = postorder.nth(s.cursor)
      val advanced = { ...s, cursor: s.cursor + 1 }
      if (s.blocked.contains(id) or not(s.remaining.contains(id))) advanced
      else tryRemove(advanced, id, legacy)
    },
  }

  action scenario(faults: Set[int], absent: Set[int], legacy: bool): bool =
    if (s.phase == New) start(faults, absent)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action completeStep = scenario(Set(), Set(), false)
  action childFailureStep = scenario(Set(2), Set(), false)
  action twoFailuresStep = scenario(Set(2, 3), Set(), false)
  action retryStep = scenario(Set(), Set(3), false)
  action legacyStep = scenario(Set(2), Set(), true)

  action step = any {
    all {
      nondet faults = Set(Set(), Set(1), Set(2), Set(2, 3), Set(3), Set(0)).oneOf()
      start(faults, Set()),
    },
    advance(false),
  }

  val Safety = all {
    s.attempted.foldl(true, (valid, id) => valid and not(s.blocked.contains(id))),
    s.remaining.forall(id => ancestors(id).subseteq(s.remaining)),
    s.phase == Done implies s.remaining == failedLineage(s.faults),
    s.phase == Done implies s.firstError ==
      postorder.foldl(-1, (first, id) => if (first == -1 and s.faults.contains(id)) id else first),
  }
}
