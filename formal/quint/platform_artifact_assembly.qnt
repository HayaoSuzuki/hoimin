// Downloads independently observe each build receipt before assembling a release.
module PlatformArtifactAssembly {
  type Platform = Windows | Linux | MacOS
  type Kind = Standalone | Wheel | StandaloneSbom | WheelSbom
  type Member = { platform: Platform, kind: Kind }
  type Transfer = Pending | Valid | NoDigest | WrongDigest | Duplicate | Swapped | Overlap | Partial
  type Outcome = Collecting | Rejected | Assembled
  type State = { received: Platform -> Transfer, outcome: Outcome, checksumsValid: bool }

  pure val platforms = Set(Windows, Linux, MacOS)
  pure val kinds = Set(Standalone, Wheel, StandaloneSbom, WheelSbom)
  pure val archives = Set(Valid, NoDigest, WrongDigest, Duplicate, Swapped, Overlap, Partial)
  pure def inventory(platform: Platform): Set[Member] = kinds.map(kind => { platform: platform, kind: kind })

  var s: State
  action init = s' = {
    received: platforms.mapBy(_ => Pending), outcome: Collecting, checksumsValid: false,
  }

  pure def other(platform: Platform): Platform = if (platform == Windows) Linux else Windows

  // A flat destination retains only one value for a repeated filename.
  pure def flatNames(platform: Platform, archive: Transfer): Set[Member] = match archive {
    | Pending => Set()
    | Swapped => inventory(other(platform))
    | Overlap => inventory(platform).union(Set({ platform: other(platform), kind: Wheel }))
    | Partial => inventory(platform).exclude(Set({ platform: platform, kind: Wheel }))
    | _ => inventory(platform)
  }

  pure def admitted(platform: Platform, archive: Transfer): bool =
    not(archive.in(Set(Pending, NoDigest, WrongDigest, Duplicate))) and
      flatNames(platform, archive) == inventory(platform)

  action receive(platform: Platform, archive: Transfer): bool = all {
    s.outcome == Collecting,
    s.received.get(platform) == Pending,
    archive != Pending,
    s' = { ...s, received: s.received.put(platform, archive) },
  }

  val allApproved = platforms.forall(platform => admitted(platform, s.received.get(platform)))
  pure val releaseInventory: Set[Member] =
    platforms.fold(Set(), (assets, platform) => assets.union(inventory(platform)))

  val legacyAccepts = platforms.fold(Set(), (assets, platform) =>
    assets.union(flatNames(platform, s.received.get(platform)))) == releaseInventory

  action finish(isolated: bool, checksumsValid: bool): bool = all {
    s.outcome == Collecting,
    platforms.forall(platform => s.received.get(platform) != Pending),
    val inventoryAccepted = if (isolated) allApproved else legacyAccepts
    s' = { ...s, checksumsValid: checksumsValid,
      outcome: if (inventoryAccepted and checksumsValid) Assembled else Rejected },
  }

  action step = {
    nondet platform = platforms.oneOf()
    nondet archive = archives.oneOf()
    nondet checksumsValid = Bool.oneOf()
    any { receive(platform, archive), finish(true, checksumsValid), s' = s }
  }

  action swappedStep(isolated: bool): bool =
    if (s.received.get(Windows) == Pending) receive(Windows, Swapped)
    else if (s.received.get(Linux) == Pending) receive(Linux, Swapped)
    else if (s.received.get(MacOS) == Pending) receive(MacOS, Valid)
    else if (s.outcome == Collecting) finish(isolated, true)
    else s' = s

  action refusesSwappedArchivesStep = swappedStep(true)
  action overlaysPlatformArchivesStep = swappedStep(false)

  val Safety = s.outcome == Assembled implies (allApproved and s.checksumsValid)
}
