module CgroupMemberSweep {
  type Phase = New | Read | Members | Done
  type Reply = Delivered | Moved | Denied
  type Fault = NoFault | ReadFault | MemberFault
  type Group = { readable: bool, members: List[Reply] }
  type Candidate = { group: int, member: int }
  type State = { phase: Phase, groups: List[Group], limit: int, group: int, member: int,
    reads: List[int], attempted: List[Candidate], firstFault: Fault, timedOut: bool }
  var s: State

  pure val unreadable = { readable: false, members: [] }
  pure val empty = { readable: true, members: [] }
  pure val healthy = { readable: true, members: [Delivered] }
  pure val mixed = { readable: true, members: [Denied, Delivered] }
  pure val moved = { readable: true, members: [Moved] }

  action init = s' = { phase: New, groups: [], limit: 0, group: 0, member: 0,
    reads: [], attempted: [], firstFault: NoFault, timedOut: false }

  action start(groups: List[Group], limit: int): bool = all {
    s.phase == New,
    s' = { ...s, phase: Read, groups: groups, limit: limit },
  }

  pure def nextGroup(current: State): State = {
    val nextIndex = current.group + 1
    { ...current, group: nextIndex, member: 0,
      phase: if (nextIndex == current.groups.length()) Done else Read }
  }

  pure def record(current: State, fault: Fault): State =
    if (current.firstFault == NoFault) { ...current, firstFault: fault } else current

  pure def completeRead(current: State, legacy: bool): State = {
    val group = current.groups.nth(current.group)
    val seen = { ...current, reads: current.reads.append(current.group) }
    if (not(group.readable)) {
      val failed = record(seen, ReadFault)
      if (legacy) { ...failed, phase: Done } else nextGroup(failed)
    } else if (group.members.length() == 0) nextGroup(seen)
    else { ...seen, phase: Members }
  }

  pure def completeMember(current: State, legacy: bool): State = {
    val members = current.groups.nth(current.group).members
    val reply = members.nth(current.member)
    val seen = { ...current, member: current.member + 1,
      attempted: current.attempted.append({ group: current.group, member: current.member }) }
    val observed = if (reply == Denied) record(seen, MemberFault) else seen
    if (legacy and reply == Denied) { ...observed, phase: Done }
    else if (observed.member == members.length()) nextGroup(observed)
    else observed
  }

  action work(legacy: bool): bool = all {
    s.phase.in(Set(Read, Members)),
    s' = if (s.reads.length() + s.attempted.length() == s.limit) {
      ...s, phase: Done, timedOut: true
    } else if (s.phase == Read) completeRead(s, legacy) else completeMember(s, legacy),
  }

  action scenario(groups: List[Group], limit: int, legacy: bool): bool =
    if (s.phase == New) start(groups, limit)
    else if (s.phase == Done) s' = s
    else work(legacy)

  action deniedStep = scenario([mixed, healthy], 8, false)
  action unreadableStep = scenario([unreadable, healthy], 8, false)
  action firstFailureStep = scenario([mixed, unreadable, healthy], 8, false)
  action timeoutStep = scenario([mixed, healthy], 2, false)
  action timeoutAloneStep = scenario([healthy], 1, false)
  action cleanStep = scenario([empty, moved], 8, false)
  action legacyStep = scenario([mixed, healthy], 8, true)
  action legacyReadFailureStep = scenario([unreadable, healthy], 8, true)

  action step = any {
    all {
      nondet first = Set(unreadable, empty, healthy, mixed, moved).oneOf()
      nondet second = Set(unreadable, empty, healthy, mixed, moved).oneOf()
      nondet limit = Set(0, 1, 2, 3, 8).oneOf()
      start([first, second], limit),
    },
    work(false),
  }

  val Safety = all {
    s.reads.length() + s.attempted.length() <= s.limit,
    (s.phase == Done and not(s.timedOut)) implies s.group == s.groups.length(),
    s.timedOut implies s.reads.length() + s.attempted.length() == s.limit,
    s.attempted.indices().forall(i => {
      val candidate = s.attempted.nth(i)
      s.groups.nth(candidate.group).readable
    }),
  }
}
