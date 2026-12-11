// Payload symbols stand in for ordinary bytes. CR and LF represent the exact
// line ending bytes. The decoded-frame outcome comes from the separate decoder.
module SmokeReportWire {
  type Byte = PayloadA | PayloadB | CR | LF
  type Wire = List[Byte]
  type Saved = Complete(Wire) | Truncated | Trailing | Invalid
  type Phase = WaitingForStdout | WaitingForReport | Comparing | Accepted | Rejected
  type State = {
    phase: Phase, raw: Wire, captured: Wire, saved: Saved, completedRun: bool,
  }

  var s: State
  pure val crlf = [PayloadA, CR, LF, PayloadB, CR, LF]
  pure val lf = [PayloadA, LF, PayloadB, LF]
  pure val cr = [PayloadA, CR, PayloadB, CR]
  pure val possibleWires = Set(crlf, lf, cr, [PayloadA, CR, LF, PayloadB, LF, CR],
    [PayloadA, LF, PayloadB], [PayloadB, LF, PayloadA, LF])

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

  action verify = all {
    s.phase == Comparing,
    val accepted = s.completedRun and s.saved == Complete(s.captured)
    s' = { ...s, phase: if (accepted) Accepted else Rejected },
  }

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

  val Safety = s.phase.in(Set(Accepted, Rejected)) implies
    ((s.phase == Accepted) == (s.completedRun and s.saved == Complete(s.raw)))
}
