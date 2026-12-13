module PyPIPublishedReadback {
  type Version = Original | Edited | Replaced
  type File = { version: Version, digestMatches: bool }
  type Directory = Published | Replacement | Unopened
  type Phase = Opening | Initial | Reading | Hashing(int) | Done
  type State = { phase: Phase, live: int -> File, initial: int -> Version,
    checked: Set[int], sampledDigestMatches: bool, accepted: bool,
    visible: Directory, opened: Directory, inventory: Directory }

  var s: State
  pure val members = Set(1, 2)

  action init = s' = { phase: Opening,
    live: members.mapBy(_ => { version: Original, digestMatches: true }),
    initial: members.mapBy(_ => Original), checked: Set(),
    sampledDigestMatches: false, accepted: false,
    visible: Published, opened: Unopened, inventory: Unopened }

  pure def fileAt(directory: Directory, file: File): File =
    if (directory == Replacement) { version: Original, digestMatches: true } else file

  def inventoryFile(file: int): File = fileAt(s.inventory, s.live.get(file))

  action replacePath = all {
    s.phase != Done and s.visible == Published,
    s' = { ...s, visible: Replacement },
  }

  action openDirectory = all {
    s.phase == Opening,
    s' = if (s.visible == Published)
      { ...s, phase: Initial, opened: s.visible } else { ...s, phase: Done },
  }

  action captureInventory(bindDirectory: bool): bool = all {
    s.phase == Initial,
    val target = if (bindDirectory) s.opened else s.visible
    s' = { ...s, phase: Reading, inventory: target,
      initial: members.mapBy(file => fileAt(target, s.live.get(file)).version) },
  }

  action change(file: int, version: Version, digestMatches: bool): bool = all {
    s.phase != Done and file.in(members) and version.in(Set(Edited, Replaced)),
    s.live.get(file).version == Original,
    s' = { ...s, live: s.live.put(file, { version: version, digestMatches: digestMatches }) },
  }

  action openMember(file: int): bool = all {
    s.phase == Reading and file.in(members.exclude(s.checked)),
    val current = inventoryFile(file)
    s' = if (current.version == s.initial.get(file))
      { ...s, phase: Hashing(file), sampledDigestMatches: current.digestMatches }
      else { ...s, phase: Done },
  }

  action finishHash(file: int): bool = all {
    s.phase == Hashing(file),
    s' = if (s.sampledDigestMatches and inventoryFile(file).version == s.initial.get(file))
      { ...s, phase: Reading, checked: s.checked.union(Set(file)) }
      else { ...s, phase: Done },
  }

  def allVersionsMatch: bool =
    members.forall(file => inventoryFile(file).version == s.initial.get(file))

  action finishReadback(checkVersions: bool): bool = all {
    s.phase == Reading and s.checked == members,
    s' = { ...s, phase: Done, accepted: not(checkVersions) or allVersionsMatch },
  }

  action verifyNext = match s.phase {
    | Opening => openDirectory
    | Initial => captureInventory(true)
    | Reading => if (s.checked == members) finishReadback(true)
      else { nondet file = members.exclude(s.checked).oneOf() openMember(file) }
    | Hashing(file) => finishHash(file)
    | Done => s' = s
  }

  action step = {
    nondet file = members.oneOf()
    nondet version = Set(Edited, Replaced).oneOf()
    nondet goodDigest = Bool.oneOf()
    any { verifyNext, change(file, version, goodDigest), replacePath }
  }

  action changesAfterFirstHash(checkVersions: bool): bool = match s.phase {
    | Opening => openDirectory
    | Initial => captureInventory(true)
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

  action replacedBeforeInventoryStep = match s.phase {
    | Opening => if (s.live.get(1).digestMatches) change(1, Edited, false) else openDirectory
    | Initial => if (s.visible == Published) replacePath else captureInventory(true)
    | _ => verifyNext
  }

  val Safety = s.accepted implies s.phase == Done and s.checked == members
    and s.inventory == Published and allVersionsMatch
    and members.forall(file => s.live.get(file).digestMatches)
}
