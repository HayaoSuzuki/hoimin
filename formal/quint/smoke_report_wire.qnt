// Symbols stand for distinct byte sequences. The decoded-frame outcome comes
// from the separate decoder. The JSON grammar covers representative records.
module SmokeReportWire {
  // Offsets model values adjacent to i32::MIN and i32::MAX.
  type ExitCode = IntegerZero | NonzeroInteger | LowerEdge(int) | UpperEdge(int)
    | NegativeZero | DecimalZero | ExponentZero | FalseValue | NullValue
  type ConfigValue = BareNaN | BareInfinity | BareNegativeInfinity
    | QuotedNaN | QuotedInfinity | QuotedNegativeInfinity | LargeExponent | NegativeLargeExponent | JsonNull
  type ReportObject = InitialEvent | SummaryFields | MutantFields | OutcomeFields
    | ExecutionFields | TerminationFields | ReuseFields | OpaqueFields
  type FieldName = KindField | CompleteField | ExitCodeField | OutcomeField | ExecutedField
    | ReusedField | TerminationField | OutputStateField | ExitField | StatusField | TimeoutField | UnknownField
    | OutputField | ElapsedField | CountsField
  // The offsets cover the immediate neighbors of the two unsigned limits.
  type Counter = SmallCount(int) | U64LimitOffset(int) | NanosLimitOffset(int) | NonIntegerCount
  type Spool = MissingSpool | MalformedSpool | SpoolFields({ tokenIsString: bool, retained: Counter, observed: Counter })
  type Elapsed = MissingElapsed | MalformedElapsed | ElapsedFields({ secs: Counter, nanos: Counter })
  type ExecutionEvidence = { output: Spool, elapsed: Elapsed }
  type ResourceMode = HardMode | BestEffortMode | UnknownMode | NonStringMode | MissingMode
  type ResourceControl = ControlFields({ mode: ResourceMode, mechanismIsString: bool }) | MalformedControl
  type BaselineTermination = ExitPayload(ExitCode) | UnsuccessfulName | MalformedTermination
  type BaselineEvidence = {
    termination: BaselineTermination, elapsedMillis: Counter, output: Spool,
    mode: ResourceMode, extraField: bool,
  }
  type ProcessEvidence = { control: ResourceControl, baseline: BaselineEvidence, mutantModes: List[ResourceMode] }
  type ResultStatus = KilledResult | SurvivedResult | TimeoutResult | OutOfMemoryResult
    | ProcessLimitResult | ErrorResult | NotRunResult
  type OutcomeEvidence = ExitZero | ExitNonzero | CloseTimeout | ProcessTimeout | ProcessOutOfMemory
    | ProcessLimit | Cancelled | ReusedKilled | ReusedSurvived | NotRun
  type ReportedStatus = NamedStatus(ResultStatus) | MissingStatus | NonStringStatus
  type Score = ScoreRatio({ numerator: int, denominator: int }) | NonNumericScore
  type Tally = { counts: ResultStatus -> int, inconclusive: int, score: Score }
  type ReportedTally = TallyObject(Tally) | MissingTally
  type ResultEvidence = { outcomes: List[OutcomeEvidence], reported: List[ReportedStatus], tally: ReportedTally }
  type MutantId = AlphaId | BetaId
  type Identity = { id: MutantId, sequence: int }
  type ReportKind = ReportStart | ReportBaseline | MutationStart(Identity)
    | MutationFinish(Identity) | ReportDiagnostic | ReportEnd | UnknownEvent
  type ReportRun = PrimaryRun | ForeignRun
  // Small integers and offsets from 2^64 retain order without large TLC literals.
  type EventSequence = IntegerSequence(int) | SequenceLimitOffset(int) | InvalidSequence
  type Envelope = { role: ReportKind, runId: ReportRun, sequence: EventSequence, currentSchema: bool }
  type Replay = {
    started: bool, baseline: bool, finished: bool, previous: EventSequence,
    seen: Set[MutantId], active: Set[Identity], valid: bool,
  }
  type ObjectNames = { site: ReportObject, names: List[FieldName] }
  type Token = RunSummary(ExitCode) | MutantTermination(ExitCode) | CR | LF | StringOpen | StringClose
    | Nel | LineSeparator | ParagraphSeparator | Space | Tab | NoBreakSpace | FileSeparator
    | VerticalTab | FormFeed | RunConfig(List[ConfigValue]) | FieldNames(ObjectNames) | MutantEvidence(ExecutionEvidence)
    | ReportResult(ResultEvidence) | ReportLifecycle(List[Envelope]) | ReportProcessEvidence(ProcessEvidence)
  type ParserPolicy = {
    unicodeLines: bool, uncheckedExits: bool, unicodeBlank: bool, nonstandardNumbers: bool,
    lastDuplicateWins: bool, partialVariantMatch: bool, ignoresExecutionEvidence: bool,
    ignoresResult: bool, ignoresLifecycle: bool, ignoresProcessEvidence: bool,
  }
  type Wire = List[Token]
  type Saved = Complete(Wire) | Truncated | Trailing | Invalid
  type Phase = WaitingForStdout | WaitingForReport | Comparing | Accepted | Rejected
  type State = {
    phase: Phase, raw: Wire, captured: Wire, saved: Saved, completedRun: bool,
  }

  var s: State
  pure val strictPolicy: ParserPolicy = {
    unicodeLines: false, uncheckedExits: false, unicodeBlank: false, nonstandardNumbers: false,
    lastDuplicateWins: false, partialVariantMatch: false, ignoresExecutionEvidence: false,
    ignoresResult: false, ignoresLifecycle: false, ignoresProcessEvidence: false,
  }
  pure val summary = RunSummary(IntegerZero)
  pure val mutant = MutantTermination(NonzeroInteger)
  pure val crlf = [mutant, CR, LF, summary, CR, LF]
  pure val lf = [mutant, LF, summary, LF]
  pure val cr = [mutant, CR, summary, CR]
  pure val endings = Set([CR], [LF], [CR, LF])
  pure val unicodeSeparators = Set(Nel, LineSeparator, ParagraphSeparator)
  pure val additionalLineBreaks = unicodeSeparators.union(Set(FileSeparator, VerticalTab, FormFeed))
  pure val additionalBlankCharacters = additionalLineBreaks.union(Set(NoBreakSpace))
  pure val blankCharacters = Set(Space, Tab)
  pure def wrappedString(separator: Token): Wire = [StringOpen, separator, StringClose]
  pure def unicodeInString(separator: Token, ending: Wire): Wire =
    [mutant].concat(ending).concat(wrappedString(separator)).concat(ending).append(summary)
  pure def unicodeBetweenObjects(separator: Token): Wire = [mutant, separator, summary, LF]
  pure def wireWithBlankRow(row: Wire, ending: Wire): Wire =
    [mutant].concat(ending).concat(row).concat(ending).append(summary).concat(ending)

  pure val bareConstants = Set(BareNaN, BareInfinity, BareNegativeInfinity)
  pure val standardConfigExamples = Set([QuotedNaN, QuotedInfinity, QuotedNegativeInfinity],
    [LargeExponent, NegativeLargeExponent], [JsonNull])
  pure val configExamples = standardConfigExamples.union(bareConstants.map(value => [value]))
    .union(Set([QuotedNaN, BareNaN, JsonNull]))
  pure def configValueWire(values: List[ConfigValue]): Wire = [RunConfig(values), LF, mutant, LF, summary, LF]

  // The field-name projection retains each member occurrence in its containing
  // object. The values collapse to an otherwise successful run.
  pure def wireWithMembers(site: ReportObject, names: List[FieldName]): Wire =
    [FieldNames({ site: site, names: names }), LF, mutant, LF, summary, LF]
  pure val duplicateSummary = wireWithMembers(SummaryFields, [CompleteField, ExitCodeField, CompleteField])
  pure val duplicateOpaque = wireWithMembers(OpaqueFields, [CompleteField, CompleteField])
  pure val uniqueSummary = wireWithMembers(SummaryFields, [KindField, CompleteField, ExitCodeField])
  pure val duplicateFieldWires = Set(
    duplicateSummary,
    wireWithMembers(InitialEvent, [KindField, KindField]),
    wireWithMembers(SummaryFields, [ExitCodeField, ExitCodeField]),
    wireWithMembers(MutantFields, [OutcomeField, OutcomeField]),
    wireWithMembers(OutcomeFields, [ExecutedField, ExecutedField]),
    wireWithMembers(OutcomeFields, [ReusedField, ReusedField]),
    wireWithMembers(ExecutionFields, [TerminationField, TerminationField]),
    wireWithMembers(ExecutionFields, [OutputStateField, OutputStateField]),
    wireWithMembers(TerminationFields, [ExitField, ExitField]),
    wireWithMembers(ReuseFields, [StatusField, StatusField]),
  )
  pure val executedOnly = wireWithMembers(OutcomeFields, [ExecutedField])
  pure val mixedOutcome = wireWithMembers(OutcomeFields, [ExecutedField, ReusedField])
  pure val mixedTermination = wireWithMembers(TerminationFields, [ExitField, TimeoutField])
  pure val malformedVariantWires = Set(
    mixedOutcome, mixedTermination,
    wireWithMembers(OutcomeFields, [ReusedField, ExecutedField]),
    wireWithMembers(OutcomeFields, [ExecutedField, UnknownField]),
    wireWithMembers(OutcomeFields, [UnknownField, ReusedField]),
    wireWithMembers(TerminationFields, [UnknownField, ExitField]),
    wireWithMembers(OutcomeFields, []),
    wireWithMembers(OutcomeFields, [UnknownField]),
    wireWithMembers(TerminationFields, []),
  )

  pure def wireWithEvidence(output: Spool, elapsed: Elapsed): Wire =
    [mutant, LF, MutantEvidence({ output: output, elapsed: elapsed }), LF, summary, LF]
  pure def spool(retained: Counter, observed: Counter): Spool =
    SpoolFields({ tokenIsString: true, retained: retained, observed: observed })
  pure def duration(secs: Counter, nanos: Counter): Elapsed =
    ElapsedFields({ secs: secs, nanos: nanos })
  pure val ordinarySpool = spool(SmallCount(1), SmallCount(2))
  pure val ordinaryElapsed = duration(SmallCount(0), SmallCount(1))
  pure val missingOutputReport = wireWithEvidence(MissingSpool, ordinaryElapsed)
  pure val maximumEvidenceReport = wireWithEvidence(
    spool(U64LimitOffset(-1), U64LimitOffset(-1)),
    duration(U64LimitOffset(-1), NanosLimitOffset(-1)))
  pure val validEvidenceWires = Set(
    wireWithEvidence(ordinarySpool, ordinaryElapsed),
    maximumEvidenceReport,
    wireWithMembers(ExecutionFields, [TerminationField, OutputStateField, OutputField, ElapsedField]),
    wireWithMembers(ReuseFields, [StatusField]),
  )
  pure val invalidEvidenceWires = Set(
    missingOutputReport,
    wireWithEvidence(ordinarySpool, MissingElapsed),
    wireWithEvidence(MalformedSpool, ordinaryElapsed),
    wireWithEvidence(ordinarySpool, MalformedElapsed),
    wireWithEvidence(SpoolFields({ tokenIsString: false, retained: SmallCount(1), observed: SmallCount(2) }), ordinaryElapsed),
    wireWithEvidence(spool(SmallCount(-1), SmallCount(2)), ordinaryElapsed),
    wireWithEvidence(spool(SmallCount(1), NonIntegerCount), ordinaryElapsed),
    wireWithEvidence(spool(U64LimitOffset(0), SmallCount(2)), ordinaryElapsed),
    wireWithEvidence(ordinarySpool, duration(U64LimitOffset(0), SmallCount(1))),
    wireWithEvidence(ordinarySpool, duration(SmallCount(0), NanosLimitOffset(0))),
    wireWithEvidence(ordinarySpool, duration(SmallCount(0), NonIntegerCount)),
    wireWithMembers(ExecutionFields, [TerminationField, OutputStateField, ElapsedField]),
    wireWithMembers(ExecutionFields, [TerminationField, OutputStateField, OutputField, ElapsedField, UnknownField]),
    wireWithMembers(ReuseFields, [StatusField, UnknownField]),
  )

  pure def wireWithProcessEvidence(evidence: ProcessEvidence): Wire =
    [mutant, LF, ReportProcessEvidence(evidence), LF, summary, LF]
  pure val ordinaryBaseline: BaselineEvidence = {
    termination: ExitPayload(IntegerZero), elapsedMillis: SmallCount(1), output: ordinarySpool,
    mode: BestEffortMode, extraField: false,
  }
  pure val ordinaryProcessEvidence: ProcessEvidence = {
    baseline: ordinaryBaseline, control: ControlFields({ mode: BestEffortMode, mechanismIsString: true }),
    mutantModes: [BestEffortMode],
  }
  pure def wireWithBaseline(baseline: BaselineEvidence): Wire =
    wireWithProcessEvidence({ ...ordinaryProcessEvidence, baseline: baseline })
  pure val missingBaselineOutputReport = wireWithBaseline({ ...ordinaryBaseline, output: MissingSpool })
  pure val validProcessWires = Set(
    wireWithProcessEvidence(ordinaryProcessEvidence),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence, mutantModes: [BestEffortMode, HardMode] }),
    wireWithBaseline({ ...ordinaryBaseline, mode: HardMode, elapsedMillis: U64LimitOffset(-1),
      output: spool(U64LimitOffset(-1), U64LimitOffset(-1)) }),
  )
  pure val invalidProcessWires = Set(
    missingBaselineOutputReport,
    wireWithBaseline({ ...ordinaryBaseline, output: MalformedSpool }),
    wireWithBaseline({ ...ordinaryBaseline, termination: ExitPayload(NonzeroInteger) }),
    wireWithBaseline({ ...ordinaryBaseline, termination: ExitPayload(DecimalZero) }),
    wireWithBaseline({ ...ordinaryBaseline, termination: UnsuccessfulName }),
    wireWithBaseline({ ...ordinaryBaseline, termination: MalformedTermination }),
    wireWithBaseline({ ...ordinaryBaseline, elapsedMillis: NonIntegerCount }),
    wireWithBaseline({ ...ordinaryBaseline, elapsedMillis: U64LimitOffset(0) }),
    wireWithBaseline({ ...ordinaryBaseline, elapsedMillis: SmallCount(-1) }),
    wireWithBaseline({ ...ordinaryBaseline, mode: NonStringMode }),
    wireWithBaseline({ ...ordinaryBaseline, mode: UnknownMode }),
    wireWithBaseline({ ...ordinaryBaseline, mode: MissingMode }),
    wireWithBaseline({ ...ordinaryBaseline, extraField: true }),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence, control: MalformedControl }),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence,
      control: ControlFields({ mode: NonStringMode, mechanismIsString: true }) }),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence,
      control: ControlFields({ mode: HardMode, mechanismIsString: false }) }),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence, mutantModes: [BestEffortMode, NonStringMode] }),
    wireWithProcessEvidence({ ...ordinaryProcessEvidence, mutantModes: [MissingMode] }),
  )

  pure val resultStatuses = Set(KilledResult, SurvivedResult, TimeoutResult, OutOfMemoryResult,
    ProcessLimitResult, ErrorResult, NotRunResult)
  pure def scoreRatio(numerator: int, denominator: int): Score =
    ScoreRatio({ numerator: numerator, denominator: denominator })
  pure def resultTally(killed: int, survived: int, errorCount: int, inconclusive: int, score: Score): ReportedTally =
    TallyObject({
      counts: resultStatuses.mapBy(status => match status {
        | KilledResult => killed
        | SurvivedResult => survived
        | ErrorResult => errorCount
        | _ => 0
      }),
      inconclusive: inconclusive,
      score: score,
    })

  pure def wireWithResult(outcomes: List[OutcomeEvidence], reported: List[ReportedStatus], tally: ReportedTally): Wire =
    [mutant, LF, summary, LF, ReportResult({ outcomes: outcomes, reported: reported, tally: tally }), LF]

  pure val killedTally = resultTally(1, 0, 0, 0, scoreRatio(1, 1))
  pure val killedStatus = NamedStatus(KilledResult)
  pure val survivedStatus = NamedStatus(SurvivedResult)
  pure val killAndReuse = [ExitNonzero, ReusedSurvived, ExitZero]
  pure val correctMixedStatus = [killedStatus, survivedStatus, survivedStatus]
  pure val fractionalResultReport = wireWithResult(killAndReuse, correctMixedStatus,
    resultTally(1, 2, 0, 0, scoreRatio(1, 3)))
  pure val wrongStatusReport = wireWithResult([ExitNonzero], [survivedStatus], killedTally)
  pure val wrongScoreReport = wireWithResult(killAndReuse, correctMixedStatus,
    resultTally(1, 2, 0, 0, scoreRatio(1, 2)))
  pure val validResultWires = Set(fractionalResultReport,
    wireWithResult([ReusedKilled], [killedStatus], killedTally))
  pure val invalidResultWires = Set(
    wrongStatusReport, wrongScoreReport,
    wireWithResult([ExitNonzero], [MissingStatus], killedTally),
    wireWithResult([ExitNonzero], [NonStringStatus], killedTally),
    wireWithResult([ExitNonzero], [killedStatus], MissingTally),
    wireWithResult([ExitNonzero], [killedStatus], resultTally(2, 0, 0, 0, scoreRatio(1, 1))),
    wireWithResult([ExitNonzero], [killedStatus], resultTally(1, 0, 0, 0, NonNumericScore)),
    wireWithResult([ExitNonzero, CloseTimeout], [killedStatus, NamedStatus(ErrorResult)],
      resultTally(1, 0, 1, 1, scoreRatio(1, 1))),
    wireWithResult([ExitNonzero, CloseTimeout], [killedStatus, survivedStatus],
      resultTally(1, 0, 1, 1, scoreRatio(1, 1))),
  )

  // Preserve event order and identity in the lifecycle projection. The outer
  // byte comparison still treats this projection as part of the saved report.
  pure def wireWithLifecycle(events: List[Envelope]): Wire =
    [mutant, LF, summary, LF, ReportLifecycle(events), LF]
  pure def reportEvent(sequence: int, role: ReportKind): Envelope = {
    role: role, runId: PrimaryRun, sequence: IntegerSequence(sequence), currentSchema: true,
  }
  pure val alphaIdentity: Identity = { id: AlphaId, sequence: 1 }
  pure val betaIdentity: Identity = { id: BetaId, sequence: 2 }
  pure val reportHeader = reportEvent(1, ReportStart)
  pure val reportBaseline = reportEvent(2, ReportBaseline)
  pure val startAlpha = reportEvent(3, MutationStart(alphaIdentity))
  pure val finishAlpha = reportEvent(4, MutationFinish(alphaIdentity))
  pure val reportEnd = reportEvent(5, ReportEnd)
  pure val finishedMutation = [reportHeader, reportBaseline, startAlpha, finishAlpha]
  pure val missingStartReport = wireWithLifecycle([reportHeader, reportBaseline, finishAlpha, reportEnd])
  pure val sequenceGapReport = wireWithLifecycle(finishedMutation.append(reportEvent(9, ReportEnd)))
  pure val validLifecycleWires = Set(
    wireWithLifecycle(finishedMutation.append(reportEnd)), sequenceGapReport,
    wireWithLifecycle(finishedMutation.concat([
      { ...reportEvent(5, ReportDiagnostic), sequence: SequenceLimitOffset(-2) },
      { ...reportEnd, sequence: SequenceLimitOffset(-1) },
    ])),
    wireWithLifecycle([reportHeader, reportBaseline, startAlpha, reportEvent(4, MutationStart(betaIdentity)),
      reportEvent(5, MutationFinish(betaIdentity)), reportEvent(6, ReportDiagnostic),
      reportEvent(7, MutationFinish(alphaIdentity)), reportEvent(8, ReportEnd)]),
  )
  pure val invalidLifecycleWires = Set(
    missingStartReport,
    wireWithLifecycle(finishedMutation.append(reportEvent(4, ReportEnd))),
    wireWithLifecycle(finishedMutation.append(reportEvent(2, ReportEnd))),
    wireWithLifecycle(finishedMutation.append({ ...reportEnd, sequence: SequenceLimitOffset(0) })),
    wireWithLifecycle(finishedMutation.concat([
      { ...reportEvent(5, ReportDiagnostic), sequence: SequenceLimitOffset(-1) }, reportEvent(6, ReportEnd),
    ])),
    wireWithLifecycle(finishedMutation.append({ ...reportEnd, sequence: InvalidSequence })),
    wireWithLifecycle(finishedMutation.append({ ...reportEnd, runId: ForeignRun })),
    wireWithLifecycle(finishedMutation.append({ ...reportEnd, currentSchema: false })),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, UnknownEvent), reportEvent(6, ReportEnd)])),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, ReportStart), reportEvent(6, ReportEnd)])),
    wireWithLifecycle(finishedMutation.concat([reportEnd, reportEvent(6, ReportDiagnostic), reportEvent(7, ReportEnd)])),
    wireWithLifecycle([reportHeader, startAlpha, finishAlpha, reportEnd]),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, ReportBaseline), reportEvent(6, ReportEnd)])),
    wireWithLifecycle([reportHeader, reportEvent(2, MutationStart(alphaIdentity)),
      reportEvent(3, ReportBaseline), finishAlpha, reportEnd]),
    wireWithLifecycle([reportHeader, reportBaseline, reportEvent(3, MutationStart(betaIdentity)), finishAlpha, reportEnd]),
    wireWithLifecycle([reportHeader, reportBaseline, reportEvent(3, MutationStart({ ...alphaIdentity, sequence: 2 })),
      finishAlpha, reportEnd]),
    wireWithLifecycle([reportHeader, reportBaseline, startAlpha, reportEvent(4, MutationStart(alphaIdentity)),
      reportEvent(5, MutationFinish(alphaIdentity)), reportEvent(6, ReportEnd)]),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, MutationStart(alphaIdentity)),
      reportEvent(6, MutationFinish(alphaIdentity)), reportEvent(7, ReportEnd)])),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, MutationFinish(alphaIdentity)), reportEvent(6, ReportEnd)])),
    wireWithLifecycle(finishedMutation.concat([reportEvent(5, MutationStart(betaIdentity)), reportEvent(6, ReportEnd)])),
  )

  pure val i32Examples = Set(IntegerZero, NonzeroInteger, LowerEdge(0), LowerEdge(1),
    UpperEdge(-1), UpperEdge(0))
  pure val otherExitCodes = Set(LowerEdge(-1), UpperEdge(1), NegativeZero, DecimalZero,
    ExponentZero, FalseValue, NullValue)
  pure val exitCodes = i32Examples.union(otherExitCodes)
  pure def summaryExitWire(code: ExitCode): Wire = [mutant, LF, RunSummary(code), LF]
  pure def mutantExitWire(code: ExitCode): Wire = [MutantTermination(code), LF, summary, LF]
  pure val acceptedWires = Set(crlf, lf, cr, [mutant, CR, LF, summary, LF, CR],
    [mutant, LF, summary], [summary, LF, mutant, LF]).union(
    unicodeSeparators.fold(Set(), (wires, separator) =>
      wires.union(endings.map(ending => unicodeInString(separator, ending)))))
    .union(i32Examples.map(mutantExitWire))
    .union(endings.map(ending => wireWithBlankRow([Space, Tab], ending)))
    .union(standardConfigExamples.map(configValueWire))
    .union(Set(uniqueSummary, duplicateOpaque, executedOnly,
      wireWithMembers(OutcomeFields, [ReusedField]), wireWithMembers(TerminationFields, [ExitField])))
    .union(validEvidenceWires).union(validResultWires).union(validLifecycleWires).union(validProcessWires)
  pure val possibleWires = acceptedWires.union(unicodeSeparators.map(unicodeBetweenObjects))
    .union(exitCodes.map(summaryExitWire)).union(exitCodes.map(mutantExitWire))
    .union(additionalBlankCharacters.fold(Set(), (wires, token) =>
      wires.union(endings.map(ending => wireWithBlankRow([Space, token, Tab], ending)))))
    .union(configExamples.map(configValueWire))
    .union(duplicateFieldWires).union(malformedVariantWires).union(invalidEvidenceWires).union(invalidResultWires)
    .union(invalidLifecycleWires).union(invalidProcessWires)

  pure def records(wire: Wire, unicodeLines: bool): List[Wire] = {
    val result = wire.foldl({ rows: [], row: [] }, (prior, token) =>
      if (token == CR or token == LF or (unicodeLines and token.in(additionalLineBreaks))) {
        val rows = if (prior.row == []) prior.rows else prior.rows.append(prior.row)
        { rows: rows, row: [] }
      } else { ...prior, row: prior.row.append(token) })
    if (result.row == []) result.rows else result.rows.append(result.row)
  }

  pure val jsonRecords = exitCodes.map(code => [RunSummary(code)])
    .union(exitCodes.map(code => [MutantTermination(code)]))
    .union(unicodeSeparators.map(wrappedString))
  pure def isBlankRecord(row: Wire, unicodeBlank: bool): bool =
    row.foldl(true, (blank, token) => blank and
      (token.in(blankCharacters) or (unicodeBlank and token.in(additionalBlankCharacters))))

  pure def checkedFields(site: ReportObject): Set[FieldName] = match site {
    | InitialEvent => Set(KindField)
    | SummaryFields => Set(KindField, CompleteField, ExitCodeField, CountsField)
    | MutantFields => Set(KindField, OutcomeField, StatusField)
    | OutcomeFields => Set(ExecutedField, ReusedField)
    | ExecutionFields => Set(TerminationField, OutputStateField, OutputField, ElapsedField)
    | TerminationFields => Set(ExitField)
    | ReuseFields => Set(StatusField)
    | OpaqueFields => Set()
  }

  pure def uniqueCheckedFields(site: ReportObject, names: List[FieldName]): bool = {
    val checked = checkedFields(site)
    names.foldl({ seen: Set(), unique: true }, (prior, name) =>
      if (name.in(checked)) {
        seen: prior.seen.union(Set(name)),
        unique: prior.unique and not(name.in(prior.seen)),
      } else prior).unique
  }

  pure def validTaggedObject(objectNames: ObjectNames): bool =
    if (objectNames.site.in(Set(OutcomeFields, TerminationFields))) {
      // Check the decoded map shape. Repeated checked names are validated separately.
      val names = objectNames.names.foldl(Set(), (seen, name) => seen.union(Set(name)))
      names.size() == 1 and names.subseteq(checkedFields(objectNames.site))
    } else true

  pure def completeOutcomeFields(objectNames: ObjectNames): bool =
    if (objectNames.site.in(Set(ExecutionFields, ReuseFields))) {
      val names = objectNames.names.foldl(Set(), (seen, name) => seen.union(Set(name)))
      names == checkedFields(objectNames.site)
    } else true

  pure def validCounter(counter: Counter, nanosField: bool): bool = match counter {
    | SmallCount(value) => value >= 0 and (not(nanosField) or value < 1000000000)
    | U64LimitOffset(offset) => not(nanosField) and offset < 0
    | NanosLimitOffset(offset) => not(nanosField) or offset < 0
    | NonIntegerCount => false
  }

  pure def validOutputReference(spoolRef: Spool): bool = match spoolRef {
    | SpoolFields(output) => output.tokenIsString and
        validCounter(output.retained, false) and validCounter(output.observed, false)
    | _ => false
  }

  pure def validEvidence(evidence: ExecutionEvidence): bool = {
    val elapsedValid = match evidence.elapsed {
      | ElapsedFields(elapsed) => validCounter(elapsed.secs, false) and validCounter(elapsed.nanos, true)
      | _ => false
    }
    validOutputReference(evidence.output) and elapsedValid
  }

  pure def validResourceMode(mode: ResourceMode): bool = mode.in(Set(HardMode, BestEffortMode))

  pure def validProcessEvidence(evidence: ProcessEvidence): bool = {
    val headerValid = match evidence.control {
      | ControlFields(control) => validResourceMode(control.mode) and control.mechanismIsString
      | MalformedControl => false
    }
    val baseline = evidence.baseline
    headerValid and not(baseline.extraField) and baseline.termination == ExitPayload(IntegerZero)
      and validCounter(baseline.elapsedMillis, false) and validOutputReference(baseline.output)
      and validResourceMode(baseline.mode)
      and evidence.mutantModes.foldl(true, (valid, mode) => valid and validResourceMode(mode))
  }

  pure def outcomeStatus(outcome: OutcomeEvidence): ResultStatus = match outcome {
    | ExitZero => SurvivedResult
    | ExitNonzero => KilledResult
    | CloseTimeout => ErrorResult
    | ProcessTimeout => TimeoutResult
    | ProcessOutOfMemory => OutOfMemoryResult
    | ProcessLimit => ProcessLimitResult
    | Cancelled => NotRunResult
    | ReusedKilled => KilledResult
    | ReusedSurvived => SurvivedResult
    | NotRun => NotRunResult
  }

  // Represent the score by a small exact ratio. Subprocess replay also checks the JSON number.
  pure def validResult(result: ResultEvidence): bool = {
    val derived = result.outcomes.foldl([], (prior, outcome) => prior.append(outcomeStatus(outcome)))
    val counts = resultStatuses.mapBy(status => derived.foldl(0, (total, observed) =>
      if (status == observed) total + 1 else total))
    val killed = counts.get(KilledResult)
    val decidable = killed + counts.get(SurvivedResult)
    val inconclusive = derived.length() - decidable
    val reported = derived.foldl([], (prior, status) => prior.append(NamedStatus(status)))
    reported == result.reported and decidable > 0 and inconclusive == 0 and
      match result.tally {
        | TallyObject(tally) => tally.counts == counts and tally.inconclusive == inconclusive and
            match tally.score {
              | ScoreRatio(ratio) => ratio.denominator > 0 and ratio.numerator * decidable == killed * ratio.denominator
              | _ => false
            }
        | _ => false
      }
  }

  pure def sequenceIncreases(previous: EventSequence, current: EventSequence): bool = match current {
    | IntegerSequence(value) => value >= 0 and match previous {
        | IntegerSequence(prior) => value > prior
        | _ => false
      }
    | SequenceLimitOffset(offset) => offset < 0 and match previous {
        | SequenceLimitOffset(prior) => offset > prior
        | IntegerSequence(_) => true
        | InvalidSequence => false
      }
    | InvalidSequence => false
  }

  pure def replayEvent(prior: Replay, event: Envelope, runId: ReportRun): Replay = {
    if (not(prior.valid) or prior.finished or not(event.currentSchema) or event.runId != runId
        or not(sequenceIncreases(prior.previous, event.sequence)))
      { ...prior, valid: false }
    else {
      val state = { ...prior, previous: event.sequence }
      if (not(state.started)) { ...state, started: true, valid: event.role == ReportStart }
      else match event.role {
        | ReportBaseline => { ...state, baseline: true, valid: not(state.baseline) }
        | MutationStart(identity) => {
            ...state, active: state.active.union(Set(identity)), seen: state.seen.union(Set(identity.id)),
            valid: state.baseline and not(identity.id.in(state.seen)),
          }
        | MutationFinish(identity) => {
            ...state, active: state.active.exclude(Set(identity)), valid: identity.in(state.active),
          }
        | ReportDiagnostic => state
        | ReportEnd => { ...state, finished: true, valid: state.active == Set() }
        | _ => { ...state, valid: false }
      }
    }
  }

  pure def validLifecycle(events: List[Envelope]): bool =
    if (events == []) false
    else {
      val runId = events.nth(0).runId
      val empty: Replay = {
        started: false, baseline: false, finished: false, previous: IntegerSequence(-1),
        seen: Set(), active: Set(), valid: true,
      }
      val replay = events.foldl(empty, (prior, event) => replayEvent(prior, event, runId))
      replay.valid and replay.finished
    }

  pure def parsesProjectedRecord(row: Wire, policy: ParserPolicy): bool =
    if (row.length() != 1) false
    else match row.nth(0) {
      | RunConfig(values) => values.foldl(true, (valid, value) =>
          valid and (policy.nonstandardNumbers or not(value.in(bareConstants))))
      | FieldNames(objectNames) =>
          (policy.lastDuplicateWins or uniqueCheckedFields(objectNames.site, objectNames.names))
          and (policy.partialVariantMatch or validTaggedObject(objectNames))
          and (policy.ignoresExecutionEvidence or completeOutcomeFields(objectNames))
      | MutantEvidence(evidence) => policy.ignoresExecutionEvidence or validEvidence(evidence)
      | ReportResult(result) => policy.ignoresResult or validResult(result)
      | ReportLifecycle(events) => policy.ignoresLifecycle or validLifecycle(events)
      | ReportProcessEvidence(evidence) => policy.ignoresProcessEvidence or validProcessEvidence(evidence)
      | _ => false
    }

  pure def parsesRecords(wire: Wire, policy: ParserPolicy): bool =
    records(wire, policy.unicodeLines).foldl(true, (valid, row) =>
      valid and (row.in(jsonRecords) or isBlankRecord(row, policy.unicodeBlank)
        or parsesProjectedRecord(row, policy)))

  pure def summaryExitSucceeds(code: ExitCode, uncheckedExits: bool): bool =
    code == IntegerZero or (uncheckedExits and code.in(Set(NegativeZero, DecimalZero, ExponentZero, FalseValue)))

  pure def mutantExitConclusive(code: ExitCode, uncheckedExits: bool): bool = match code {
    | IntegerZero => true
    | NonzeroInteger => true
    | LowerEdge(offset) => uncheckedExits or offset >= 0
    | UpperEdge(offset) => uncheckedExits or offset <= 0
    | NegativeZero => uncheckedExits
    | _ => false
  }

  pure def checksExitCodes(wire: Wire, uncheckedExits: bool): bool = {
    val result = wire.foldl({ successful: false, conclusive: false }, (prior, token) => match token {
      | RunSummary(code) => { ...prior, successful: summaryExitSucceeds(code, uncheckedExits) }
      | MutantTermination(code) => { ...prior, conclusive: prior.conclusive or mutantExitConclusive(code, uncheckedExits) }
      | _ => prior
    })
    result.successful and result.conclusive
  }

  pure def normalized(bytes: Wire): Wire = {
    val result = bytes.foldl({ wire: [], pendingCR: false }, (prior, byte) => {
      val flushed = if (prior.pendingCR) prior.wire.append(LF) else prior.wire
      val wire = if (byte == CR or (prior.pendingCR and byte == LF)) flushed else flushed.append(byte)
      { wire: wire, pendingCR: byte == CR }
    })
    if (result.pendingCR) result.wire.append(LF) else result.wire
  }

  action init = s' = {
    phase: WaitingForStdout, raw: [], captured: [], saved: Invalid, completedRun: false,
  }

  action capture(bytes: Wire, textPipe: bool): bool = all {
    s.phase == WaitingForStdout,
    s' = { ...s, phase: WaitingForReport, raw: bytes,
      captured: if (textPipe) normalized(bytes) else bytes },
  }

  action decode(saved: Saved, completedRun: bool): bool = all {
    s.phase == WaitingForReport,
    s' = { ...s, phase: Comparing, saved: saved, completedRun: completedRun },
  }

  action verifyWithPolicy(policy: ParserPolicy): bool = all {
    s.phase == Comparing,
    val accepted = s.completedRun and s.saved == Complete(s.captured)
      and parsesRecords(s.captured, policy) and checksExitCodes(s.captured, policy.uncheckedExits)
    s' = { ...s, phase: if (accepted) Accepted else Rejected },
  }

  action verifyWithLinePolicy(unicodeLines: bool): bool = verifyWithPolicy({ ...strictPolicy, unicodeLines: unicodeLines })
  action verify = verifyWithPolicy(strictPolicy)

  action step = any {
    {
      nondet bytes = possibleWires.oneOf()
      capture(bytes, false)
    },
    {
      nondet saved = possibleWires.map(bytes => Complete(bytes)).union(Set(Truncated, Trailing, Invalid)).oneOf()
      nondet completed = Set(true, false).oneOf()
      decode(saved, completed)
    },
    verify,
  }

  action crlfComparisonWithPolicy(textPipe: bool, report: Wire): bool = match s.phase {
    | WaitingForStdout => capture(crlf, textPipe)
    | WaitingForReport => decode(Complete(report), true)
    | Comparing => verify
    | _ => s' = s
  }

  action identicalNewlinesStep = crlfComparisonWithPolicy(false, crlf)
  action mismatchingNewlinesStep = crlfComparisonWithPolicy(false, lf)
  action normalizesStdoutStep = crlfComparisonWithPolicy(true, lf)

  action equalReportStep(wire: Wire): bool = match s.phase {
    | WaitingForStdout => capture(wire, false)
    | WaitingForReport => decode(Complete(wire), true)
    | Comparing => verify
    | _ => s' = s
  }

  action separatorInsideStringStep = equalReportStep(unicodeInString(LineSeparator, [LF]))
  action separatorBetweenObjectsStep = equalReportStep(unicodeBetweenObjects(LineSeparator))
  action booleanSummaryExitStep = equalReportStep(summaryExitWire(FalseValue))
  action mutantExitAboveI32Step = equalReportStep(mutantExitWire(UpperEdge(1)))

  pure val asciiBlankReport = wireWithBlankRow([Space, Tab], [CR, LF])
  pure val unicodeBlankReport = wireWithBlankRow([Space, NoBreakSpace, Tab], [LF])
  action asciiBlankReportStep = equalReportStep(asciiBlankReport)
  action unicodeBlankReportStep = equalReportStep(unicodeBlankReport)
  action skipsInvalidBlankRecordStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, unicodeBlank: true }) else unicodeBlankReportStep

  action bareConstantReportStep = equalReportStep(configValueWire([QuotedNaN, BareNaN, JsonNull]))
  action quotedConstantsReportStep = equalReportStep(configValueWire([QuotedNaN, QuotedInfinity, QuotedNegativeInfinity]))
  action acceptsBareConstantStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, nonstandardNumbers: true }) else bareConstantReportStep

  action duplicateSummaryStep = equalReportStep(duplicateSummary)
  action opaqueDuplicateStep = equalReportStep(duplicateOpaque)
  action acceptsLastDuplicateStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, lastDuplicateWins: true }) else duplicateSummaryStep

  action singleOutcomeStep = equalReportStep(executedOnly)
  action mixedOutcomeStep = equalReportStep(mixedOutcome)
  action mixedTerminationStep = equalReportStep(mixedTermination)
  action acceptsPartialVariantStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, partialVariantMatch: true }) else mixedOutcomeStep

  action missingOutputStep = equalReportStep(missingOutputReport)
  action maximumEvidenceStep = equalReportStep(maximumEvidenceReport)
  action acceptsUncheckedEvidenceStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, ignoresExecutionEvidence: true }) else missingOutputStep

  action wrongStatusStep = equalReportStep(wrongStatusReport)
  action wrongScoreStep = equalReportStep(wrongScoreReport)
  action fractionalResultStep = equalReportStep(fractionalResultReport)
  action acceptsUncheckedResultStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, ignoresResult: true }) else wrongStatusStep

  action acceptsUncheckedLifecycleStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, ignoresLifecycle: true })
    else equalReportStep(missingStartReport)

  action acceptsUncheckedProcessEvidenceStep =
    if (s.phase == Comparing) verifyWithPolicy({ ...strictPolicy, ignoresProcessEvidence: true })
    else equalReportStep(missingBaselineOutputReport)

  val Safety = s.phase.in(Set(Accepted, Rejected)) implies
    ((s.phase == Accepted) ==
      (s.completedRun and s.saved == Complete(s.raw) and s.raw.in(acceptedWires)))
}
