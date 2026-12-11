// Symbols stand for distinct byte sequences. The decoded-frame outcome comes
// from the separate decoder. The JSON grammar covers representative records.
module SmokeReportWire {
  type Token = PayloadA | PayloadB | CR | LF | StringOpen | StringClose
    | Nel | LineSeparator | ParagraphSeparator
  type Wire = List[Token]
  type Saved = Complete(Wire) | Truncated | Trailing | Invalid
  type Phase = WaitingForStdout | WaitingForReport | Comparing | Accepted | Rejected
  type State = {
    phase: Phase, raw: Wire, captured: Wire, saved: Saved, completedRun: bool,
  }

  var s: State
  pure val crlf = [PayloadA, CR, LF, PayloadB, CR, LF]
  pure val lf = [PayloadA, LF, PayloadB, LF]
  pure val cr = [PayloadA, CR, PayloadB, CR]
  pure val unicodeSeparators = Set(Nel, LineSeparator, ParagraphSeparator)
  pure def wrappedString(separator: Token): Wire = [StringOpen, separator, StringClose]
  pure def unicodeInString(separator: Token, ending: Wire): Wire =
    [PayloadA].concat(ending).concat(wrappedString(separator)).concat(ending)
  pure def unicodeBetweenObjects(separator: Token): Wire = [PayloadA, separator, PayloadB, LF]
  pure val wellFormedWires = Set(crlf, lf, cr, [PayloadA, CR, LF, PayloadB, LF, CR],
    [PayloadA, LF, PayloadB], [PayloadB, LF, PayloadA, LF]).union(
    unicodeSeparators.fold(Set(), (wires, separator) =>
      wires.union(Set([CR], [LF], [CR, LF]).map(ending => unicodeInString(separator, ending)))))
  pure val possibleWires = wellFormedWires.union(unicodeSeparators.map(unicodeBetweenObjects))

  pure def records(wire: Wire, unicodeLines: bool): List[Wire] = {
    val result = wire.foldl({ rows: [], row: [] }, (prior, token) =>
      if (token == CR or token == LF or (unicodeLines and token.in(unicodeSeparators))) {
        val rows = if (prior.row == []) prior.rows else prior.rows.append(prior.row)
        { rows: rows, row: [] }
      } else { ...prior, row: prior.row.append(token) })
    if (result.row == []) result.rows else result.rows.append(result.row)
  }

  pure val jsonRecords = Set([PayloadA], [PayloadB]).union(unicodeSeparators.map(wrappedString))
  pure def parsesRecords(wire: Wire, unicodeLines: bool): bool =
    records(wire, unicodeLines).foldl(true, (valid, row) => valid and row.in(jsonRecords))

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

  action verifyWithLinePolicy(unicodeLines: bool): bool = all {
    s.phase == Comparing,
    val accepted = s.completedRun and s.saved == Complete(s.captured)
      and parsesRecords(s.captured, unicodeLines)
    s' = { ...s, phase: if (accepted) Accepted else Rejected },
  }

  action verify = verifyWithLinePolicy(false)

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

  val Safety = s.phase.in(Set(Accepted, Rejected)) implies
    ((s.phase == Accepted) ==
      (s.completedRun and s.saved == Complete(s.raw) and s.raw.in(wellFormedWires)))
}
