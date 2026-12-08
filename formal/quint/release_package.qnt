// The destination is opened before the first member is written. ZIP closes on
// a body error; the tar context leaves out end-of-archive blocks in that case.
module ReleasePackage {
  type Format = Zip | TarGz
  type Platform = Windows | Linux | Macos | Other
  type Member = Executable | Readme | License | RuffLicense | ZstdLicense
  type Source = File | Empty | Directory | LinkToFile | LinkToEmpty | Missing
  type Stored = StoredFile | EmptyFile | StoredDirectory | StoredLink
  type Probe = Present | EmptyExecutable | MissingExecutable
  type Destination = Absent | Previous | DirectoryAtPath
  type Phase = Idle | Start | Writing | Closing | Done
  type Result = Pending | Packaged | InvalidVersion | UnknownPlatform | BinaryMissing |
    BinaryEmpty | MkdirFailed | OpenFailed | MissingMember | DirectoryMember | CloseFailed | GzipCloseFailed
  type Scenario = CanonicalZip | CanonicalLinux | CanonicalMacos | MissingZipLicense | MissingTarLicense |
    ZipDirectory | TarDirectory | ZipBinaryDirectory | TarBinaryDirectory | ZipLink | ZipEmptyLink |
    TarLink | TarBinaryLink | LateEmptyBinary | ZipCloseFailure |
    TarCloseFailure | TarBodyFailureWithCloseFault | ZipBodyFailureWithCloseFault |
    TarGzipCloseFailure | TarGzipExitFailure |
    BadVersion | BadPlatform | NoBinary | ZeroBinary | CannotMakeDirectory | CannotOpenArchive
  type Inputs = { versionOK: bool, platform: Platform, probe: Probe, mkdirOK: bool,
    prior: Destination, specialMember: Member, specialSource: Source,
    readmeEmpty: bool, closeOK: bool, gzipCloseOK: bool }
  type Entry = { member: Member, kind: Stored, forcedMode: bool }
  type State = { scenario: Scenario, phase: Phase, opened: bool, entries: List[Entry],
    error: Result, sealed: bool, result: Result }

  var s: State
  pure val inventory = [Executable, Readme, License, RuffLicense, ZstdLicense]
  pure val regular: Inputs = { versionOK: true, platform: Linux, probe: Present, mkdirOK: true,
    prior: Previous, specialMember: License, specialSource: File, readmeEmpty: false,
    closeOK: true, gzipCloseOK: true }

  pure def inputs(scenario: Scenario): Inputs = match scenario {
    | CanonicalZip => { ...regular, platform: Windows }
    | CanonicalLinux => regular
    | CanonicalMacos => { ...regular, platform: Macos }
    | MissingZipLicense => { ...regular, platform: Windows, specialSource: Missing }
    | MissingTarLicense => { ...regular, specialSource: Missing }
    | ZipDirectory => { ...regular, platform: Windows, specialSource: Directory }
    | TarDirectory => { ...regular, specialSource: Directory }
    | ZipBinaryDirectory => { ...regular, platform: Windows, specialMember: Executable, specialSource: Directory }
    | TarBinaryDirectory => { ...regular, specialMember: Executable, specialSource: Directory }
    | ZipLink => { ...regular, platform: Windows, specialSource: LinkToFile }
    | ZipEmptyLink => { ...regular, platform: Windows, specialSource: LinkToEmpty, readmeEmpty: true }
    | TarLink => { ...regular, specialSource: LinkToFile }
    | TarBinaryLink => { ...regular, specialMember: Executable, specialSource: LinkToFile }
    | LateEmptyBinary => { ...regular, specialMember: Executable, specialSource: Empty }
    | ZipCloseFailure => { ...regular, platform: Windows, closeOK: false }
    | TarCloseFailure => { ...regular, closeOK: false }
    | TarBodyFailureWithCloseFault => { ...regular, specialSource: Missing, closeOK: false }
    | ZipBodyFailureWithCloseFault => { ...regular, platform: Windows, specialSource: Missing, closeOK: false }
    | TarGzipCloseFailure => { ...regular, gzipCloseOK: false }
    | TarGzipExitFailure => { ...regular, specialSource: Missing, gzipCloseOK: false }
    | BadVersion => { ...regular, versionOK: false, platform: Other, probe: MissingExecutable }
    | BadPlatform => { ...regular, platform: Other, probe: MissingExecutable }
    | NoBinary => { ...regular, probe: MissingExecutable }
    | ZeroBinary => { ...regular, probe: EmptyExecutable }
    | CannotMakeDirectory => { ...regular, mkdirOK: false, prior: Absent }
    | CannotOpenArchive => { ...regular, prior: DirectoryAtPath }
  }

  val spec = inputs(s.scenario)
  val format = if (spec.platform == Windows) Zip else TarGz
  val outputIsPrevious = not(s.opened) and spec.prior == Previous

  pure def preflight(i: Inputs): Result =
    if (not(i.versionOK)) InvalidVersion
    else if (i.platform == Other) UnknownPlatform
    else if (i.probe == MissingExecutable) BinaryMissing
    else if (i.probe == EmptyExecutable) BinaryEmpty
    else if (not(i.mkdirOK)) MkdirFailed
    else if (i.prior == DirectoryAtPath) OpenFailed
    else Pending

  action init = s' = { scenario: CanonicalLinux, phase: Idle, opened: false, entries: [],
    error: Pending, sealed: false, result: Pending }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Start, scenario: scenario },
  }

  action openArchive = all {
    s.phase == Start,
    val result = preflight(spec)
    s' = if (result == Pending) { ...s, phase: Writing, opened: true }
      else { ...s, phase: Done, result: result },
  }

  pure def stored(source: Source, format: Format): Stored = match source {
    | Empty => EmptyFile
    | Directory => StoredDirectory
    | LinkToFile => if (format == Zip) StoredFile else StoredLink
    | LinkToEmpty => if (format == Zip) EmptyFile else StoredLink
    | _ => StoredFile
  }

  action writeNext = all {
    s.phase == Writing,
    val member = inventory.nth(s.entries.length())
    val source = if (spec.specialMember == member) spec.specialSource
      else if (member == Readme and spec.readmeEmpty) Empty else File
    val outcome = if (source == Missing) MissingMember
      else if (source == Directory and format == TarGz) DirectoryMember else Pending
    val entry = { member: member, kind: stored(source, format), forcedMode: member == Executable and format == TarGz }
    s' = if (outcome != Pending) { ...s, phase: Closing, error: outcome }
      else { ...s, entries: s.entries.append(entry),
        phase: if (s.entries.length() + 1 == inventory.length()) Closing else Writing },
  }

  action finish(acceptPrefix: bool): bool = all {
    s.phase == Closing,
    val normalClose = format == Zip or s.error == Pending
    val outcome = if (format == TarGz and not(spec.gzipCloseOK)) GzipCloseFailed
      else if (normalClose and not(spec.closeOK)) CloseFailed
      else if (s.error == Pending or acceptPrefix) Packaged else s.error
    s' = { ...s, phase: Done, result: outcome, sealed: normalClose },
  }

  action advance(acceptPrefix: bool): bool = match s.phase {
    | Start => openArchive
    | Writing => writeNext
    | Closing => finish(acceptPrefix)
    | _ => s' = s
  }

  pure val cases = Set(CanonicalZip, CanonicalLinux, CanonicalMacos, MissingZipLicense, MissingTarLicense,
    ZipDirectory, TarDirectory, ZipBinaryDirectory, TarBinaryDirectory, ZipLink, ZipEmptyLink, TarLink,
    TarBinaryLink, LateEmptyBinary, ZipCloseFailure, TarCloseFailure,
    TarBodyFailureWithCloseFault, ZipBodyFailureWithCloseFault, TarGzipCloseFailure, TarGzipExitFailure, BadVersion, BadPlatform, NoBinary,
    ZeroBinary, CannotMakeDirectory, CannotOpenArchive)

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else advance(false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false)
  action canonicalZipStep = scenarioStep(CanonicalZip)
  action canonicalTarStep = scenarioStep(CanonicalLinux)
  action missingZipMemberStep = scenarioStep(MissingZipLicense)
  action missingTarMemberStep = scenarioStep(MissingTarLicense)
  action zipDirectoryStep = scenarioStep(ZipDirectory)
  action tarDirectoryStep = scenarioStep(TarDirectory)
  action completeBytesWithCloseErrorStep = scenarioStep(TarCloseFailure)
  action invalidVersionStep = scenarioStep(BadVersion)
  action acceptsPartialPackageStep = if (s.phase == Idle) begin(MissingZipLicense) else advance(true)

  val Safety = all {
    s.entries.length() <= inventory.length(),
    s.entries.indices().forall(i => {
      val entry = s.entries.nth(i)
      entry.member == inventory.nth(i)
        and (entry.forcedMode == (entry.member == Executable and format == TarGz))
    }),
    (s.phase == Done) iff s.result != Pending,
    not(s.opened) implies (s.entries == [] and not(s.sealed)),
    (s.phase == Done and not(s.opened)) implies s.result == preflight(spec),
    (s.result == Packaged) implies (s.opened and s.sealed and s.entries.length() == inventory.length()),
    (s.phase == Done and s.opened and s.error != Pending) implies (s.sealed == (format == Zip)),
  }
}
