// Candidate selection precedes the shared preview and publication inventory check.
// Lean and the Python replay cover the string and JSON boundaries directly.
module ReleaseAdmission {
  type Platform = Windows | Linux | MacOS
  type Version = Stable | Preview | InvalidVersion
  type Tag = StableTag | PreviewTag | InvalidTag
  type Release = Published | Draft | Prerelease | WrongTag | FalseLikeValue | MalformedJson | NonObject
  type Kind = Exact | ReorderedLinux | CompatibleOnly | UppercaseExtension | Unrecognized
  type Wheel = { platform: Platform, version: Version, kind: Kind }
  type Input = { version: Version, tag: Tag, release: Release, wheels: List[Wheel],
    supportingAssetsOK: bool, caseSensitive: bool }
  type Phase = Idle | Starting | MetadataOrAssets | WheelCounts | Finished
  type Result = Pending | InvalidReleaseVersion | InvalidReleaseTag | BadReleaseJson |
    BadReleaseShape | WrongRelease | BadPlatformCount(Platform) | UnexpectedAssets |
    WrongWheelInventory | Admitted
  type State = { input: Input, assembly: Phase, preparation: Phase,
    selected: int, assemblyResult: Result, preparationResult: Result }

  var s: State

  pure val platforms = [Windows, Linux, MacOS]
  pure val goodWheels = platforms.foldl([], (wheels, platform) =>
    wheels.append({ platform: platform, version: Stable, kind: Exact }))
  pure val normal: Input = { version: Stable, tag: StableTag, release: Published,
    wheels: goodWheels, supportingAssetsOK: true, caseSensitive: true }

  pure val reordered = { platform: Linux, version: Stable, kind: ReorderedLinux }
  pure val alias = { ...normal, wheels: goodWheels.replaceAt(1,
    { platform: Linux, version: Stable, kind: CompatibleOnly }) }
  pure val falseLike = { ...normal, release: FalseLikeValue }
  pure val repeated = { ...normal, wheels: goodWheels.append(alias.wheels.nth(1)) }
  pure val uppercaseExtra = { ...normal, wheels: goodWheels.append(
    { platform: MacOS, version: Stable, kind: UppercaseExtension }) }
  pure val preview = { ...normal, version: Preview, tag: PreviewTag,
    wheels: platforms.foldl([], (wheels, platform) => wheels.append(
      { platform: platform, version: Preview, kind: Exact })) }

  action init = s' = { input: normal, assembly: Idle, preparation: Idle,
    selected: 0, assemblyResult: Pending, preparationResult: Pending }

  action begin(input: Input): bool = all {
    s.assembly == Idle and s.preparation == Idle,
    s' = { ...s, input: input, assembly: Starting, preparation: Starting },
  }

  // Either order of exactly the two supported Linux tags identifies one
  // Linux wheel. The release source model pins the selected filename.
  pure def published(wheel: Wheel): bool =
    wheel.kind == Exact or (wheel.platform == Linux and wheel.kind == ReorderedLinux)

  pure def compatible(wheel: Wheel, version: Version, platform: Platform): bool =
    wheel.version == version and wheel.platform == platform and (published(wheel) or wheel.kind == CompatibleOnly)

  pure def candidateCount(input: Input, platform: Platform): int = input.wheels.foldl(0,
    (count, wheel) => if (compatible(wheel, input.version, platform)) count + 1 else count)

  pure def validAssemblyAssets(input: Input): bool = input.supportingAssetsOK and input.wheels.length() == 3

  action assemble = all {
    not(s.assembly.in(Set(Idle, Finished))),
    s' = match s.assembly {
      | Starting => if (s.input.version == InvalidVersion) { ...s, assembly: Finished, assemblyResult: InvalidReleaseVersion }
        else { ...s, assembly: WheelCounts }
      | WheelCounts => {
        val platform = platforms.nth(s.selected)
        if (candidateCount(s.input, platform) != 1)
          { ...s, assembly: Finished, assemblyResult: BadPlatformCount(platform) }
        else { ...s, selected: s.selected + 1,
          assembly: if (s.selected + 1 == platforms.length()) MetadataOrAssets else WheelCounts }
      }
      | MetadataOrAssets => { ...s, assembly: Finished,
        assemblyResult: if (validAssemblyAssets(s.input)) Admitted else UnexpectedAssets }
      | _ => s
    },
  }

  pure def metadataResult(release: Release): Result = match release {
    | Published => Pending
    | MalformedJson => BadReleaseJson
    | NonObject => BadReleaseShape
    | _ => WrongRelease
  }

  pure def validWheels(input: Input, version: Version): bool = {
    val seen = input.wheels.foldl([], (wheels, wheel) =>
      if (input.caseSensitive and wheel.kind == UppercaseExtension) wheels else wheels.append(wheel))
    seen.length() == platforms.length() and platforms.indices().forall(index =>
      seen.foldl(0, (count, wheel) =>
        if (wheel.version == version and published(wheel) and wheel.platform == platforms.nth(index)) count + 1 else count) == 1)
  }

  action prepareWith(acceptFalseLike: bool): bool = all {
    not(s.preparation.in(Set(Idle, Finished))),
    s' = match s.preparation {
      | Starting => if (s.input.tag != StableTag) { ...s, preparation: Finished, preparationResult: InvalidReleaseTag }
        else { ...s, preparation: MetadataOrAssets }
      | MetadataOrAssets => {
        val result = metadataResult(s.input.release)
        if (result == Pending or (acceptFalseLike and s.input.release == FalseLikeValue))
          { ...s, preparation: WheelCounts }
        else { ...s, preparation: Finished, preparationResult: result }
      }
      | WheelCounts => { ...s, preparation: Finished,
        preparationResult: if (validWheels(s.input, Stable)) Admitted else WrongWheelInventory }
      | _ => s
    },
  }

  action prepare = prepareWith(false)

  pure def assemblyRule(input: Input): Result = {
    val badCounts = platforms.foldl([], (rejected, platform) =>
      if (candidateCount(input, platform) != 1) rejected.append(platform) else rejected)
    if (input.version == InvalidVersion) InvalidReleaseVersion
    else if (badCounts.length() != 0) BadPlatformCount(badCounts.nth(0))
    else if (validAssemblyAssets(input)) Admitted else UnexpectedAssets
  }

  pure def publishable(input: Input): bool =
    assemblyRule(input) == Admitted and validWheels(input, input.version)

  pure def preparationRule(input: Input): Result =
    if (input.tag != StableTag) InvalidReleaseTag
    else if (metadataResult(input.release) != Pending) metadataResult(input.release)
    else if (validWheels(input, Stable)) Admitted else WrongWheelInventory

  pure val examples = Set(normal, alias, falseLike, repeated, uppercaseExtra, preview,
    { ...normal, wheels: goodWheels.replaceAt(1, reordered) },
    { ...normal, wheels: goodWheels.replaceAt(2, reordered) },
    { ...preview, wheels: preview.wheels.replaceAt(1, { ...reordered, version: Preview }) },
    { ...preview, wheels: preview.wheels.replaceAt(1, { platform: Linux, kind: CompatibleOnly, version: Preview }) },
    { ...uppercaseExtra, caseSensitive: false }, { ...normal, version: InvalidVersion },
    { ...normal, tag: InvalidTag, release: MalformedJson }, { ...normal, release: MalformedJson },
    { ...normal, release: NonObject }, { ...normal, release: WrongTag },
    { ...normal, release: Draft }, { ...normal, release: Prerelease },
    { ...normal, supportingAssetsOK: false })

  action step = if (s.assembly == Idle) {
    nondet example = examples.oneOf()
    begin(example)
  } else any { assemble, prepare }

  action scenario(input: Input): bool =
    if (s.assembly == Idle) begin(input)
    else if (s.assembly != Finished) assemble
    else prepare

  action stableStep = scenario(normal)
  action compatibleWheelStep = scenario(alias)
  action previewStep = scenario(preview)
  action falseLikeMetadataStep = scenario(falseLike)
  action secondCompatibleWheelStep = scenario(repeated)
  action uppercaseExtraStep = scenario(uppercaseExtra)
  action truthinessStep =
    if (s.assembly == Idle) begin(falseLike) else prepareWith(true)

  val Safety = all {
    (s.assembly == Finished) implies s.assemblyResult == assemblyRule(s.input),
    (s.preparation == Finished) implies s.preparationResult == preparationRule(s.input),
    (publishable(s.input) and s.input.version == Stable and s.input.tag == StableTag
      and s.input.release == Published) implies preparationRule(s.input) == Admitted,
    (s.preparationResult == Admitted) implies s.input.tag == StableTag and s.input.release == Published,
  }
}
