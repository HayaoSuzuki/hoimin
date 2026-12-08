// The destination is opened before the first member is written. ZIP closes on
// a body error; the tar context leaves out end-of-archive blocks in that case.
module ReleasePackage {
  type Format = Zip | TarGz
  type Platform = Windows | Linux | Macos | Other
  type Member = Executable | Readme | License | RuffLicense | ZstdLicense
  type Source = File | Empty | Directory | LinkToFile | LinkToEmpty | Missing
  type Stored = StoredFile | EmptyFile | ShortFile(int) | GrownFile(int) | StoredDirectory | StoredLink | StoredHardLink(Member)
  // Shared layouts represent distinct hard-linked paths with observable file identity.
  type Layout = Distinct | SharedLicenses | ExecutableReadme | LicenseAndRuff | ReadmeAndLicense
  type Target = NoTarget | Earlier(Member)
  type Probe = Present | EmptyExecutable | MissingExecutable
  type Destination = Absent | Previous | DirectoryAtPath
  type ReadEvent = ReadsNormally | ReadFailsAfter({ written: int, size: int })
    | EndsEarly({ available: int, size: int }) | EofProbeFails(int) | Grows({ sampled: int, extra: int })
  type Interruption = NoInterruption | InterruptedMember({ member: Member, written: int, declaredSize: int })
  type Phase = Idle | Start | Writing | Closing | Done
  type Result = Pending | Packaged | InvalidVersion | UnknownPlatform | BinaryMissing |
    BinaryEmpty | MkdirFailed | OpenFailed | MissingMember | DirectoryMember | MemberReadFailed |
    UnexpectedEof | CloseFailed | GzipCloseFailed
  type Copy = { kind: Stored, error: Result, interrupted: Interruption }
  type Scenario = CanonicalZip | CanonicalLinux | CanonicalMacos | MissingZipLicense | MissingTarLicense |
    ZipDirectory | TarDirectory | ZipBinaryDirectory | TarBinaryDirectory | ZipLink | ZipEmptyLink |
    TarLink | TarBinaryLink | LateEmptyBinary | ZipCloseFailure |
    TarCloseFailure | TarBodyFailureWithCloseFault | ZipBodyFailureWithCloseFault |
    TarGzipCloseFailure | TarGzipExitFailure |
    TarHardLinkedLicenses | ZipHardLinkedLicenses | TarHardLinkedEmpty | TarLinkedExecutable |
    TarSymbolicBeforeHardLink | TarHardLinkInFailedPrefix |
    ZipPartialRead | TarPartialRead | ZipFirstReadError | TarFirstReadError | ZipFinalReadError |
    ZipPartialReadWithCloseFault | TarPartialReadWithCloseFault | TarPartialReadWithGzipFault |
    TarHardLinkSkipsRead | ZipHardLinkedReadError |
    ZipEarlyEof | TarEarlyEof | ZipFirstReadEof | TarShortFinalRead |
    ZipEofProbeError | TarExactSize | ZipEmptyEofProbeError | TarDeclaredEmpty |
    TarEarlyEofWithGzipFault | ZipEarlyEofThenMissingMember |
    ZipGrowingFile | TarGrowingFile | ZipGrowingEmpty | TarGrowingEmpty |
    ZipGrowingAnchor | TarGrowingAnchor | TarGrowingEmptyAnchor | ZipGrowingAlias | TarGrowingAlias |
    TarGrowingExecutable | ZipGrowthWithCloseFailure |
    BadVersion | BadPlatform | NoBinary | ZeroBinary | CannotMakeDirectory | CannotOpenArchive
  type Inputs = { versionOK: bool, platform: Platform, probe: Probe, mkdirOK: bool,
    prior: Destination, specialMember: Member, specialSource: Source,
    readmeEmpty: bool, closeOK: bool, gzipCloseOK: bool, layout: Layout, readEvent: ReadEvent,
    readEventMember: Member }
  type Entry = { member: Member, kind: Stored, forcedMode: bool }
  type State = { scenario: Scenario, phase: Phase, opened: bool, entries: List[Entry],
    error: Result, sealed: bool, result: Result, interrupted: Interruption }

  var s: State
  pure val inventory = [Executable, Readme, License, RuffLicense, ZstdLicense]
  pure val regular: Inputs = { versionOK: true, platform: Linux, probe: Present, mkdirOK: true,
    prior: Previous, specialMember: License, specialSource: File, readmeEmpty: false,
    closeOK: true, gzipCloseOK: true, layout: Distinct, readEvent: ReadsNormally, readEventMember: License }
  pure val partialRead = ReadFailsAfter({ written: 32768, size: 48000 })
  pure val firstRead = ReadFailsAfter({ written: 0, size: 11 })
  pure val shortRead = EndsEarly({ available: 32771, size: 48000 })
  pure val growth = Grows({ sampled: 48000, extra: 17539 })
  pure val emptyGrowth = Grows({ sampled: 0, extra: 11 })
  pure val smallGrowth = Grows({ sampled: 32768, extra: 3 })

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
    | TarHardLinkedLicenses => { ...regular, layout: SharedLicenses }
    | ZipHardLinkedLicenses => { ...regular, platform: Windows, layout: SharedLicenses }
    | TarHardLinkedEmpty => { ...regular, layout: SharedLicenses, readmeEmpty: true }
    | TarLinkedExecutable => { ...regular, layout: ExecutableReadme }
    | TarSymbolicBeforeHardLink => { ...regular, layout: LicenseAndRuff, specialMember: Readme, specialSource: LinkToFile }
    | TarHardLinkInFailedPrefix => { ...regular, layout: SharedLicenses, specialMember: ZstdLicense, specialSource: Missing }
    | ZipPartialRead => { ...regular, platform: Windows, readEvent: partialRead }
    | TarPartialRead => { ...regular, readEvent: partialRead }
    | ZipFirstReadError => { ...regular, platform: Windows, readEventMember: Executable, readEvent: firstRead }
    | TarFirstReadError => { ...regular, readEventMember: Executable, readEvent: firstRead }
    | ZipFinalReadError => { ...regular, platform: Windows, readEventMember: ZstdLicense, readEvent: partialRead }
    | ZipPartialReadWithCloseFault => { ...regular, platform: Windows, closeOK: false, readEvent: partialRead }
    | TarPartialReadWithCloseFault => { ...regular, closeOK: false, readEvent: partialRead }
    | TarPartialReadWithGzipFault => { ...regular, gzipCloseOK: false, readEvent: partialRead }
    | TarHardLinkSkipsRead => { ...regular, layout: SharedLicenses, readEvent: firstRead }
    | ZipHardLinkedReadError => { ...regular, platform: Windows, layout: SharedLicenses, readEvent: firstRead }
    | ZipEarlyEof => { ...regular, platform: Windows, readEvent: shortRead }
    | TarEarlyEof => { ...regular, readEvent: shortRead }
    | ZipFirstReadEof => { ...regular, platform: Windows, readEvent: EndsEarly({ available: 0, size: 11 }) }
    | TarShortFinalRead => { ...regular, readEvent: EndsEarly({ available: 8, size: 11 }) }
    | ZipEofProbeError => { ...regular, platform: Windows, readEvent: EofProbeFails(32771) }
    | TarExactSize => { ...regular, readEvent: EofProbeFails(32771) }
    | ZipEmptyEofProbeError => { ...regular, platform: Windows, specialSource: Empty, readEvent: EofProbeFails(0) }
    | TarDeclaredEmpty => { ...regular, specialSource: Empty, readEvent: EofProbeFails(0) }
    | TarEarlyEofWithGzipFault => { ...regular, gzipCloseOK: false, readEvent: shortRead }
    | ZipEarlyEofThenMissingMember => { ...regular, platform: Windows, specialMember: ZstdLicense,
        specialSource: Missing, readEvent: shortRead }
    | ZipGrowingFile => { ...regular, platform: Windows, readEvent: growth }
    | TarGrowingFile => { ...regular, readEvent: growth }
    | ZipGrowingEmpty => { ...regular, platform: Windows, specialSource: Empty, readEvent: emptyGrowth }
    | TarGrowingEmpty => { ...regular, specialSource: Empty, readEvent: emptyGrowth }
    | ZipGrowingAnchor => { ...regular, platform: Windows, layout: ReadmeAndLicense,
        readEventMember: Readme, readEvent: smallGrowth }
    | TarGrowingAnchor => { ...regular, layout: ReadmeAndLicense, readEventMember: Readme, readEvent: smallGrowth }
    | TarGrowingEmptyAnchor => { ...regular, layout: ReadmeAndLicense, readEventMember: Readme,
        readEvent: emptyGrowth, specialMember: License, specialSource: Empty, readmeEmpty: true }
    | ZipGrowingAlias => { ...regular, platform: Windows, layout: ReadmeAndLicense, readEvent: smallGrowth }
    | TarGrowingAlias => { ...regular, layout: ReadmeAndLicense, readEvent: smallGrowth }
    | TarGrowingExecutable => { ...regular, readEventMember: Executable, readEvent: smallGrowth }
    | ZipGrowthWithCloseFailure => { ...regular, platform: Windows, readEvent: smallGrowth, closeOK: false }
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

  pure def identity(layout: Layout, member: Member): Member = match layout {
    | Distinct => member
    | SharedLicenses => if (member.in(Set(License, RuffLicense))) Readme else member
    | ExecutableReadme => if (member == Readme) Executable else member
    | LicenseAndRuff => if (member == RuffLicense) License else member
    | ReadmeAndLicense => if (member == License) Readme else member
  }

  pure def regularEntry(entry: Entry): bool = match entry.kind {
    | GrownFile(_) => true
    | _ => entry.kind.in(Set(StoredFile, EmptyFile))
  }

  pure def sameSource(layout: Layout, left: Member, right: Member): bool =
    identity(layout, left) == identity(layout, right)

  pure def sourceFor(spec: Inputs, member: Member): Source =
    if (spec.specialMember == member) spec.specialSource
    else if (sameSource(spec.layout, member, Readme) and spec.readmeEmpty) Empty else File

  pure def firstData(layout: Layout, member: Member, prior: List[Entry]): Target =
    prior.foldl(NoTarget, (found, earlier) =>
      if (found == NoTarget and regularEntry(earlier) and sameSource(layout, earlier.member, member))
        Earlier(earlier.member)
      else found)

  pure def preflight(i: Inputs): Result =
    if (not(i.versionOK)) InvalidVersion
    else if (i.platform == Other) UnknownPlatform
    else if (i.probe == MissingExecutable) BinaryMissing
    else if (i.probe == EmptyExecutable) BinaryEmpty
    else if (not(i.mkdirOK)) MkdirFailed
    else if (i.prior == DirectoryAtPath) OpenFailed
    else Pending

  action init = s' = { scenario: CanonicalLinux, phase: Idle, opened: false, entries: [],
    error: Pending, sealed: false, result: Pending, interrupted: NoInterruption }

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

  pure def dataMember(format: Format, target: Target, kind: Stored): Stored = match target {
    | NoTarget => kind
    | Earlier(member) => if (format == TarGz) StoredHardLink(member) else kind
  }

  pure def stored(source: Source, format: Format, target: Target): Stored = match source {
    | Empty => dataMember(format, target, EmptyFile)
    | Directory => StoredDirectory
    | LinkToFile => if (format == Zip) StoredFile else StoredLink
    | LinkToEmpty => if (format == Zip) EmptyFile else StoredLink
    | File => dataMember(format, target, StoredFile)
    | Missing => StoredFile
  }

  pure val tarCopyChunkSize = 16384

  pure def failedCopy(entry: Entry, error: Result, written: int, declaredSize: int): Copy = {
    kind: entry.kind, error: error,
    interrupted: InterruptedMember({ member: entry.member, written: written, declaredSize: declaredSize })
  }

  pure def copyMember(i: Inputs, format: Format, entry: Entry): Copy = {
    val copied = { kind: entry.kind, error: Pending, interrupted: NoInterruption }
    if (entry.member != i.readEventMember) copied
    else match i.readEvent {
      | ReadsNormally => copied
      | ReadFailsAfter(bytes) => if (entry.kind == StoredFile)
        failedCopy(entry, MemberReadFailed, bytes.written, if (format == Zip) bytes.written else bytes.size)
        else copied
      | EndsEarly(bytes) => if (entry.kind != StoredFile) copied
        else if (format == Zip) { ...copied, kind: ShortFile(bytes.available) }
        else failedCopy(entry, UnexpectedEof, bytes.available - bytes.available % tarCopyChunkSize, bytes.size)
      | EofProbeFails(count) => if (format == Zip and (entry.kind == StoredFile or (entry.kind == EmptyFile and count == 0)))
        failedCopy(entry, MemberReadFailed, count, count) else copied
      | Grows(change) =>
        if (entry.kind == StoredFile or (entry.kind == EmptyFile and change.sampled == 0))
          { ...copied, kind: GrownFile(if (format == Zip) change.sampled + change.extra else change.sampled) }
        else copied
    }
  }

  action writeNext = all {
    s.phase == Writing,
    val member = inventory.nth(s.entries.length())
    val source = sourceFor(spec, member)
    val outcome = if (source == Missing) MissingMember
      else if (source == Directory and format == TarGz) DirectoryMember else Pending
    val target = firstData(spec.layout, member, s.entries)
    val entry = { member: member, kind: stored(source, format, target),
      forcedMode: member == Executable and format == TarGz }
    val copied = copyMember(spec, format, entry)
    s' = if (outcome != Pending) { ...s, phase: Closing, error: outcome }
      else if (copied.error != Pending) { ...s, phase: Closing, error: copied.error,
        interrupted: copied.interrupted }
      else { ...s, entries: s.entries.append({ ...entry, kind: copied.kind }),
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
    ZeroBinary, CannotMakeDirectory, CannotOpenArchive, TarHardLinkedLicenses, ZipHardLinkedLicenses,
    TarHardLinkedEmpty, TarLinkedExecutable, TarSymbolicBeforeHardLink, TarHardLinkInFailedPrefix,
    ZipPartialRead, TarPartialRead, ZipFirstReadError, TarFirstReadError, ZipFinalReadError,
    ZipPartialReadWithCloseFault, TarPartialReadWithCloseFault, TarPartialReadWithGzipFault,
    TarHardLinkSkipsRead, ZipHardLinkedReadError, ZipEarlyEof, TarEarlyEof, ZipFirstReadEof, TarShortFinalRead,
    ZipEofProbeError, TarExactSize, ZipEmptyEofProbeError, TarDeclaredEmpty, TarEarlyEofWithGzipFault,
    ZipEarlyEofThenMissingMember, ZipGrowingFile, TarGrowingFile, ZipGrowingEmpty, TarGrowingEmpty,
    ZipGrowingAnchor, TarGrowingAnchor, TarGrowingEmptyAnchor, ZipGrowingAlias, TarGrowingAlias,
    TarGrowingExecutable, ZipGrowthWithCloseFailure)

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
  action tarHardLinkStep = scenarioStep(TarHardLinkedLicenses)
  action zipHardLinkedInputsStep = scenarioStep(ZipHardLinkedLicenses)
  action tarHardLinkInPrefixStep = scenarioStep(TarHardLinkInFailedPrefix)
  action zipPartialReadStep = scenarioStep(ZipPartialRead)
  action tarPartialReadStep = scenarioStep(TarPartialRead)
  action zipEarlyEofStep = scenarioStep(ZipEarlyEof)
  action tarEarlyEofStep = scenarioStep(TarEarlyEof)
  action zipEofProbeErrorStep = scenarioStep(ZipEofProbeError)
  action tarExactSizeStep = scenarioStep(TarExactSize)
  action zipGrowingFileStep = scenarioStep(ZipGrowingFile)
  action tarGrowingFileStep = scenarioStep(TarGrowingFile)
  action tarGrowingAnchorStep = scenarioStep(TarGrowingAnchor)
  action acceptsPartialPackageStep = if (s.phase == Idle) begin(MissingZipLicense) else advance(true)

  val Safety = all {
    s.entries.length() <= inventory.length(),
    s.entries.indices().forall(i => {
      val entry = s.entries.nth(i)
      val targetOk = match entry.kind {
        | StoredHardLink(target) => format == TarGz and s.entries.indices().exists(j => {
          val earlier = s.entries.nth(j)
          j < i and earlier.member == target and regularEntry(earlier)
            and sameSource(spec.layout, entry.member, target)
        })
        | ShortFile(written) => format == Zip and written >= 0 and entry.member == spec.readEventMember
        | GrownFile(written) => match spec.readEvent {
          | Grows(change) => entry.member == spec.readEventMember and change.extra > 0
            and written == (if (format == Zip) change.sampled + change.extra else change.sampled)
          | _ => false
        }
        | _ => true
      }
      entry.member == inventory.nth(i) and targetOk
        and (entry.forcedMode == (entry.member == Executable and format == TarGz))
    }),
    (s.phase == Done) iff s.result != Pending,
    not(s.opened) implies (s.entries == [] and s.interrupted == NoInterruption and not(s.sealed)),
    match s.interrupted {
      | NoInterruption => not(s.error.in(Set(MemberReadFailed, UnexpectedEof)))
      | InterruptedMember(entry) =>
        s.opened and s.phase.in(Set(Closing, Done)) and s.error.in(Set(MemberReadFailed, UnexpectedEof))
        and s.entries.length() < inventory.length()
        and entry.member == inventory.nth(s.entries.length()) and entry.written >= 0
        and (if (format == Zip) entry.declaredSize == entry.written else entry.declaredSize > entry.written)
        and (s.error == UnexpectedEof implies format == TarGz and entry.written % tarCopyChunkSize == 0)
    },
    (s.phase == Done and not(s.opened)) implies s.result == preflight(spec),
    (s.result == Packaged) implies (s.opened and s.sealed and s.entries.length() == inventory.length()
      and s.interrupted == NoInterruption),
    (s.phase == Done and s.opened and s.error != Pending) implies (s.sealed == (format == Zip)),
  }
}
