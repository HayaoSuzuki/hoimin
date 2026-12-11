// Lean and the workflow replays use all thirteen assets. The state machine
// represents the manifest, an archive, and the three independently signed wheels.
module ReleaseAttestation {
  type File = Manifest | Archive | WindowsWheel | LinuxWheel | MacOSWheel
  type Digest = Missing | Original(File) | Changed
  type Aggregate = NotSigned | Signed(File -> Digest)
  type Phase = Ready | Captured | SigningWheels | Verified | Failed
  type State = {
    phase: Phase, localBytes: File -> Digest, aggregate: Aggregate,
    individual: File -> Digest, signedWheels: Set[File],
  }

  pure val wheels = Set(WindowsWheel, LinuxWheel, MacOSWheel)
  pure val files = wheels.union(Set(Manifest, Archive))
  pure val approved = files.mapBy(name => Original(name))
  pure val empty = files.mapBy(_ => Missing)
  var s: State

  action init = s' = { phase: Ready, localBytes: approved, aggregate: NotSigned,
    individual: empty, signedWheels: Set(),
  }

  action capture = all {
    s.phase == Ready,
    s' = { ...s, phase: if (s.localBytes == approved) Captured else Failed },
  }

  action edit(name: File, digest: Digest): bool = all {
    s.phase.in(Set(Ready, Captured, SigningWheels)),
    s.localBytes.get(name) != digest,
    s' = { ...s, localBytes: s.localBytes.put(name, digest) },
  }

  action signAggregate(useVerified: bool): bool = all {
    s.phase == Captured,
    val subjects = if (useVerified) approved else s.localBytes
    s' = { ...s, phase: SigningWheels, aggregate: Signed(subjects) },
  }

  action signWheel(name: File, useVerified: bool): bool = all {
    s.phase == SigningWheels, wheels.exclude(s.signedWheels).contains(name),
    val digest = if (useVerified) approved.get(name) else s.localBytes.get(name)
    s' = { ...s, individual: s.individual.put(name, digest),
      signedWheels: s.signedWheels.union(Set(name)) },
  }

  action verify(requireApprovedNames: bool): bool = all {
    s.phase == SigningWheels, s.signedWheels == wheels,
    val included = files.forall(name => {
      val observed = s.localBytes.get(name)
      observed == Missing or files.exists(subject => approved.get(subject) == observed)
    })
    val verified = if (requireApprovedNames) s.localBytes == approved else included
    s' = { ...s, phase: if (verified) Verified else Failed },
  }

  action step = any {
    capture, signAggregate(true), verify(true),
    {
      nondet name = files.oneOf()
      // All other approved digests have the same checks for this name.
      val other = if (name == WindowsWheel) LinuxWheel else WindowsWheel
      nondet digest = Set(Missing, Changed, Original(name), Original(other)).oneOf()
      edit(name, digest)
    },
    {
      nondet wheel = wheels.oneOf()
      signWheel(wheel, true)
    },
  }

  action finishWheels =
    if (not(s.signedWheels.contains(WindowsWheel))) signWheel(WindowsWheel, true)
    else if (not(s.signedWheels.contains(LinuxWheel))) signWheel(LinuxWheel, true)
    else signWheel(MacOSWheel, true)

  action changedArchiveWithPolicy(useVerified: bool): bool = match s.phase {
    | Ready => capture
    | Captured =>
      if (s.localBytes.get(Archive) == Changed) signAggregate(useVerified)
      else edit(Archive, Changed)
    | SigningWheels =>
      if (s.signedWheels == wheels) verify(true) else finishWheels
    | _ => s' = s
  }
  action changedArchiveStep = changedArchiveWithPolicy(true)
  action rehashesArchiveStep = changedArchiveWithPolicy(false)

  action removedWheelWithPolicy(requireApprovedNames: bool): bool = match s.phase {
    | Ready => capture
    | Captured => signAggregate(true)
    | SigningWheels =>
      if (s.signedWheels != wheels) finishWheels
      else if (s.localBytes.get(LinuxWheel) != Missing) edit(LinuxWheel, Missing)
      else verify(requireApprovedNames)
    | _ => s' = s
  }
  action removedWheelStep = removedWheelWithPolicy(true)
  action skipsMissingWheelStep = removedWheelWithPolicy(false)

  val Safety = all {
    (s.aggregate != NotSigned) implies s.aggregate == Signed(approved),
    s.signedWheels.forall(name => s.individual.get(name) == approved.get(name)),
    (s.phase == Verified) implies all {
      s.aggregate == Signed(approved), s.signedWheels == wheels, s.localBytes == approved,
    },
  }
}
