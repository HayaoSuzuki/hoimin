module PyPIPublishedReadback {
  type Version = Original | Edited | Replaced
  type File = { version: Version, digestMatches: bool }
  type Phase = Initial | Reading | Hashing(int) | Done
  type State = { phase: Phase, live: int -> File, initial: int -> Version,
    checked: Set[int], sampledDigestMatches: bool, accepted: bool }

  var s: State
  pure val members = Set(1, 2)

  action init = s' = { phase: Initial,
    live: members.mapBy(_ => { version: Original, digestMatches: true }),
    initial: members.mapBy(_ => Original), checked: Set(),
    sampledDigestMatches: false, accepted: false }

  action captureInventory = all {
    s.phase == Initial,
    s' = { ...s, phase: Reading, initial: members.mapBy(file => s.live.get(file).version) },
  }

  action change(file: int, version: Version, digestMatches: bool): bool = all {
    s.phase != Done and file.in(members) and version.in(Set(Edited, Replaced)),
    s.live.get(file).version == Original,
    s' = { ...s, live: s.live.put(file, { version: version, digestMatches: digestMatches }) },
  }

  action openMember(file: int): bool = all {
    s.phase == Reading and file.in(members.exclude(s.checked)),
    val current = s.live.get(file)
    s' = if (current.version == s.initial.get(file))
      { ...s, phase: Hashing(file), sampledDigestMatches: current.digestMatches }
      else { ...s, phase: Done },
  }

  action finishHash(file: int): bool = all {
    s.phase == Hashing(file),
    s' = if (s.sampledDigestMatches and s.live.get(file).version == s.initial.get(file))
      { ...s, phase: Reading, checked: s.checked.union(Set(file)) }
      else { ...s, phase: Done },
  }

  def allVersionsMatch: bool =
    members.forall(file => s.live.get(file).version == s.initial.get(file))

  action finishReadback(checkVersions: bool): bool = all {
    s.phase == Reading and s.checked == members,
    s' = { ...s, phase: Done, accepted: not(checkVersions) or allVersionsMatch },
  }

  action verifyNext = match s.phase {
    | Initial => captureInventory
    | Reading => if (s.checked == members) finishReadback(true)
      else { nondet file = members.exclude(s.checked).oneOf() openMember(file) }
    | Hashing(file) => finishHash(file)
    | Done => s' = s
  }

  action step = {
    nondet file = members.oneOf()
    nondet version = Set(Edited, Replaced).oneOf()
    nondet goodDigest = Bool.oneOf()
    any { verifyNext, change(file, version, goodDigest) }
  }

  action changesAfterFirstHash(checkVersions: bool): bool = match s.phase {
    | Initial => captureInventory
    | Reading =>
      if (s.checked == Set()) openMember(1)
      else if (s.checked == members) finishReadback(checkVersions)
      else if (allVersionsMatch) change(1, Edited, false)
      else openMember(2)
    | Hashing(file) => finishHash(file)
    | Done => s' = s
  }

  action changedEarlierMemberStep = changesAfterFirstHash(true)
  action acceptsStaleChecksumStep = changesAfterFirstHash(false)

  val Safety = s.accepted implies s.phase == Done and s.checked == members
    and allVersionsMatch and members.forall(file => s.live.get(file).digestMatches)
}
