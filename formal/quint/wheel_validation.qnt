// The release preparation loop checks each wheel's digest and then its ZIP
// metadata and license contents before looking at the next wheel.
module WheelValidation {
  type Member = ExpectedMetadata | OtherMetadata | PrimaryNotice | ParserNotice | ZstdNotice | ExtraMember
  type Field = Name | Version | RequiresPython | LicenseExpression | RequiresDist
  type Value = Expected | Different | PythonReordered | PythonTabbed | PythonRepeated | Empty
  type Notice = Plain | Parser | Zstd | Unknown
  type Body = Original | CRLF | BareCR | Changed | ReadError
  type Metadata = Decoded | InvalidEncoding | UnreadableMember
  type Wheel = { digestOK: bool, zipOK: bool, members: List[Member], metadata: Metadata,
    fields: Field -> List[Value], declarations: List[Notice], bodies: Notice -> Body }
  type Phase = Idle | ReadingDigest | ReadingArchive | ReadingFields | ReadingDeclarations |
    ReadingLicenses | ReadyToStage | Rejected
  type Failure = NoFailure | WrongDigest | BadZip | AmbiguousMetadata | UndecodableMetadata |
    UnreadableMetadataMember | WrongField(Field) | WrongDeclarations | MissingLicense(Notice) |
    WrongLicense(Notice) | UnreadableLicense(Notice)
  type Variant = Normal | CorruptDigest | UnreadableZip | DuplicateExtra | SecondaryMetadata |
    UnreadableMetadata | InvalidMetadataEncoding | RepeatedName | DuplicateRequiredLicense | ReorderedSpecifiers |
    TabbedSpecifiers | RepeatedSpecifier | DuplicatePythonHeader | DuplicateLicenseExpression |
    RuntimeDependency | EmptyRuntimeDependency | UnexpectedLicense | WindowsNewlines | BareCarriageReturn |
    ModifiedLicense | MissingFile | CorruptLicenseMember
  type State = { phase: Phase, wheels: List[Wheel], index: int, position: int, failure: Failure }

  var s: State

  pure val headerOrder = [Name, Version, RequiresPython, LicenseExpression, RequiresDist]
  pure val notices = [Plain, Parser, Zstd]
  pure val requiredNotices = Set(Plain, Parser, Zstd)
  pure def distinct(items: List[a]): Set[a] = items.indices().map(i => items.nth(i))
  pure def selectList(items: List[a], retain: a => bool): List[a] =
    items.foldl([], (selected, element) => if (retain(element)) selected.append(element) else selected)

  pure val good: Wheel = { digestOK: true, zipOK: true,
    members: [ExpectedMetadata, PrimaryNotice, ParserNotice, ZstdNotice], metadata: Decoded,
    fields: distinct(headerOrder).mapBy(header => if (header == RequiresDist) [] else [Expected]),
    declarations: notices,
    bodies: requiredNotices.mapBy(_ => Original) }

  pure def wheelFor(example: Variant): Wheel = match example {
    | Normal => good
    | CorruptDigest => { ...good, digestOK: false }
    | UnreadableZip => { ...good, zipOK: false }
    | DuplicateExtra => { ...good, members: good.members.append(ExtraMember).append(ExtraMember) }
    | SecondaryMetadata => { ...good, members: good.members.append(OtherMetadata) }
    | UnreadableMetadata => { ...good, metadata: UnreadableMember }
    | InvalidMetadataEncoding => { ...good, metadata: InvalidEncoding }
    | RepeatedName => { ...good, fields: good.fields.put(Name, [Expected, Expected]) }
    | DuplicateRequiredLicense => { ...good, declarations: notices.append(Plain) }
    | ReorderedSpecifiers => { ...good, fields: good.fields.put(RequiresPython, [PythonReordered]) }
    | TabbedSpecifiers => { ...good, fields: good.fields.put(RequiresPython, [PythonTabbed]) }
    | RepeatedSpecifier => { ...good, fields: good.fields.put(RequiresPython, [PythonRepeated]) }
    | DuplicatePythonHeader => { ...good, fields: good.fields.put(RequiresPython, [Expected, PythonReordered]) }
    | DuplicateLicenseExpression => { ...good, fields: good.fields.put(LicenseExpression, [Expected, Different]) }
    | RuntimeDependency => { ...good, fields: good.fields.put(RequiresDist, [Different]) }
    | EmptyRuntimeDependency => { ...good, fields: good.fields.put(RequiresDist, [Empty]) }
    | UnexpectedLicense => { ...good, declarations: notices.append(Unknown) }
    | WindowsNewlines => { ...good, bodies: good.bodies.put(Plain, CRLF) }
    | BareCarriageReturn => { ...good, bodies: good.bodies.put(Plain, BareCR) }
    | ModifiedLicense => { ...good, bodies: good.bodies.put(Plain, Changed) }
    | MissingFile => { ...good, members: selectList(good.members, member => member != PrimaryNotice) }
    | CorruptLicenseMember => { ...good, bodies: good.bodies.put(Plain, ReadError) }
  }

  pure def archiveResult(wheel: Wheel, checkAllPaths: bool): Failure =
    if (not(wheel.zipOK)) BadZip
    else if (selectList(wheel.members, name => name.in(Set(ExpectedMetadata, OtherMetadata))) != [ExpectedMetadata]
           or (checkAllPaths and distinct(wheel.members).size() != wheel.members.length())) AmbiguousMetadata
    else match wheel.metadata {
      | InvalidEncoding => UndecodableMetadata
      | UnreadableMember => UnreadableMetadataMember
      | Decoded => NoFailure
    }

  pure def acceptsField(wheel: Wheel, header: Field): bool =
    if (header == RequiresDist) wheel.fields.get(header) == []
    else wheel.fields.get(header) == [Expected] or
      (header == RequiresPython and wheel.fields.get(header) == [PythonReordered])

  pure def smokeCommonHeaders(wheel: Wheel): bool =
    wheel.fields.get(RequiresPython).in(Set([Expected], [PythonReordered]))
      and wheel.fields.get(LicenseExpression) == [Expected]
      and wheel.fields.get(RequiresDist) == []

  pure def firstValueMatches(values: List[Value]): bool =
    if (values == []) false else values.nth(0) == Expected

  pure def legacySmokeCommonHeaders(wheel: Wheel): bool =
    firstValueMatches(wheel.fields.get(RequiresPython))
      and firstValueMatches(wheel.fields.get(LicenseExpression))
      and wheel.fields.get(RequiresDist) == []

  pure def memberForNotice(notice: Notice): Member = match notice {
    | Plain => PrimaryNotice
    | Parser => ParserNotice
    | Zstd => ZstdNotice
    | Unknown => ExtraMember
  }

  pure def licenseResult(wheel: Wheel, notice: Notice): Failure =
    if (not(distinct(wheel.members).contains(memberForNotice(notice)))) MissingLicense(notice)
    else match wheel.bodies.get(notice) {
      | Original => NoFailure
      | CRLF => NoFailure
      | ReadError => UnreadableLicense(notice)
      | _ => WrongLicense(notice)
    }

  pure def firstFailure(checks: List[Failure]): Failure =
    checks.foldl(NoFailure, (first, current) => if (first == NoFailure) current else first)

  pure def specification(wheel: Wheel): Failure = firstFailure(
    [if (wheel.digestOK) NoFailure else WrongDigest, archiveResult(wheel, true)]
      .concat(headerOrder.foldl([], (checks, header) =>
        checks.append(if (acceptsField(wheel, header)) NoFailure else WrongField(header))))
      .append(if (distinct(wheel.declarations) == requiredNotices) NoFailure else WrongDeclarations)
      .concat(notices.foldl([], (checks, notice) => checks.append(licenseResult(wheel, notice)))))

  action init = s' = { phase: Idle, wheels: [], index: 0, position: 0, failure: NoFailure }

  action begin(wheels: List[Wheel]): bool = all {
    s.phase == Idle and wheels.length() == 3,
    s' = { ...s, phase: ReadingDigest, wheels: wheels },
  }

  pure def conclude(state: State, failure: Failure, phase: Phase): State =
    if (failure == NoFailure) { ...state, phase: phase }
    else { ...state, phase: Rejected, failure: failure }

  action advanceWithChecks(checkAllPaths: bool, forbidDependencies: bool): bool = all {
    not(s.phase.in(Set(Idle, ReadyToStage, Rejected))),
    val wheel = s.wheels.nth(s.index)
    s' = match s.phase {
      | ReadingDigest => conclude(s, if (wheel.digestOK) NoFailure else WrongDigest, ReadingArchive)
      | ReadingArchive => conclude(s, archiveResult(wheel, checkAllPaths), ReadingFields)
      | ReadingFields => {
        val header = headerOrder.nth(s.position)
        val last = s.position + 1 == headerOrder.length()
        val accepted = acceptsField(wheel, header) or (header == RequiresDist and not(forbidDependencies))
        if (accepted) { ...s, phase: if (last) ReadingDeclarations else ReadingFields,
          position: if (last) 0 else s.position + 1 }
        else conclude(s, WrongField(header), ReadingFields)
      }
      | ReadingDeclarations => conclude(s,
        if (distinct(wheel.declarations) == requiredNotices) NoFailure else WrongDeclarations, ReadingLicenses)
      | ReadingLicenses => {
        val failure = licenseResult(wheel, notices.nth(s.position))
        if (failure != NoFailure) conclude(s, failure, ReadingLicenses)
        else if (s.position + 1 < notices.length()) { ...s, position: s.position + 1 }
        else if (s.index + 1 < s.wheels.length()) { ...s, phase: ReadingDigest, index: s.index + 1, position: 0 }
        else { ...s, phase: ReadyToStage }
      }
      | _ => s
    },
  }

  action advance(checkAllPaths: bool): bool = advanceWithChecks(checkAllPaths, true)

  pure val variants = Set(Normal, CorruptDigest, UnreadableZip, DuplicateExtra, SecondaryMetadata,
    UnreadableMetadata, InvalidMetadataEncoding, RepeatedName, DuplicateRequiredLicense,
    ReorderedSpecifiers, TabbedSpecifiers, RepeatedSpecifier, DuplicatePythonHeader,
    DuplicateLicenseExpression, RuntimeDependency, EmptyRuntimeDependency, UnexpectedLicense, WindowsNewlines,
    BareCarriageReturn, ModifiedLicense, MissingFile, CorruptLicenseMember)

  action step = if (s.phase == Idle) {
    nondet first = variants.oneOf()
    nondet second = variants.oneOf()
    nondet third = variants.oneOf()
    begin([wheelFor(first), wheelFor(second), wheelFor(third)])
  } else advance(true)

  action scenario(first: Variant, second: Variant, third: Variant): bool =
    if (s.phase == Idle) begin([wheelFor(first), wheelFor(second), wheelFor(third)]) else advance(true)

  action canonicalStep = scenario(Normal, Normal, Normal)
  action acceptedFormattingStep = scenario(DuplicateRequiredLicense, ReorderedSpecifiers, WindowsNewlines)
  action earlyMetadataFailureStep = scenario(Normal, RepeatedName, CorruptDigest)
  action earlyDigestFailureStep = scenario(Normal, CorruptDigest, RepeatedName)
  action rejectsOtherDuplicateStep = scenario(DuplicateExtra, Normal, Normal)
  action unreadableLicenseStep = scenario(CorruptLicenseMember, Normal, Normal)
  action rejectsRuntimeDependencyStep = scenario(RuntimeDependency, Normal, Normal)

  action ignoresUnrelatedMemberNamesStep =
    if (s.phase == Idle) begin([wheelFor(DuplicateExtra), good, good]) else advance(false)

  action ignoresRuntimeDependencyStep =
    if (s.phase == Idle) begin([wheelFor(RuntimeDependency), good, good]) else advanceWithChecks(true, false)

  val Safety = all {
    s.wheels.indices().filter(index => index < s.index).forall(index => specification(s.wheels.nth(index)) == NoFailure),
    (s.phase == Rejected) implies (s.failure != NoFailure and s.failure == specification(s.wheels.nth(s.index))),
    (s.phase == ReadyToStage) implies s.wheels.indices().forall(index =>
      specification(s.wheels.nth(index)) == NoFailure and smokeCommonHeaders(s.wheels.nth(index))),
  }
}
