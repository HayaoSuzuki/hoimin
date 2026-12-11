// Symbols stand for distinct byte sequences. The decoded-frame outcome comes
// from the separate decoder. The JSON grammar covers representative records.
module SmokeReportWire {
  // Offsets model values adjacent to i32::MIN and i32::MAX.
  type ExitCode = IntegerZero | NonzeroInteger | LowerEdge(int) | UpperEdge(int)
    | NegativeZero | DecimalZero | ExponentZero | FalseValue | NullValue
  type ConfigValue = BareNaN | BareInfinity | BareNegativeInfinity
    | QuotedNaN | QuotedInfinity | QuotedNegativeInfinity | LargeExponent | NegativeLargeExponent | JsonNull
  type Token = RunSummary(ExitCode) | MutantTermination(ExitCode) | CR | LF | StringOpen | StringClose
    | Nel | LineSeparator | ParagraphSeparator | Space | Tab | NoBreakSpace | FileSeparator
    | VerticalTab | FormFeed | RunConfig(List[ConfigValue])
  type ParserPolicy = {
    unicodeLines: bool, uncheckedExits: bool, unicodeBlank: bool, nonstandardNumbers: bool,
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
  pure val possibleWires = acceptedWires.union(unicodeSeparators.map(unicodeBetweenObjects))
    .union(exitCodes.map(summaryExitWire)).union(exitCodes.map(mutantExitWire))
    .union(additionalBlankCharacters.fold(Set(), (wires, token) =>
      wires.union(endings.map(ending => wireWithBlankRow([Space, token, Tab], ending)))))
    .union(configExamples.map(configValueWire))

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

  pure def parsesConfig(row: Wire, allowNonstandardNumbers: bool): bool =
    if (row.length() != 1) false
    else match row.nth(0) {
      | RunConfig(values) => values.foldl(true, (valid, value) =>
          valid and (allowNonstandardNumbers or not(value.in(bareConstants))))
      | _ => false
    }

  pure def parsesRecords(wire: Wire, policy: ParserPolicy): bool =
    records(wire, policy.unicodeLines).foldl(true, (valid, row) =>
      valid and (row.in(jsonRecords) or isBlankRecord(row, policy.unicodeBlank)
        or parsesConfig(row, policy.nonstandardNumbers)))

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

  val Safety = s.phase.in(Set(Accepted, Rejected)) implies
    ((s.phase == Accepted) ==
      (s.completedRun and s.saved == Complete(s.raw) and s.raw.in(acceptedWires)))
}
