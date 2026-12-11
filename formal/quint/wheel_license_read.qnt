module WheelLicenseRead {
  type Phase = Prepare | Reading | Matched | Different | BadCrc
  type Comparison = { pendingCr: bool, matched: bool, offset: int }
  type State = { phase: Phase, wire: List[int], reference: List[int], consumed: int,
    largestRead: int, comparison: Comparison, crcChecked: bool, crcValid: bool }

  var s: State

  pure val cr = 13
  pure val lf = 10
  pure val chunkLimit = 3
  pure val initialComparison = { pendingCr: false, matched: true, offset: 0 }

  pure def normalized(wire: List[int]): List[int] =
    wire.foldl({ next: 1, bytes: [] }, (result, byte) => {
      val skip = if (byte == cr and result.next < wire.length()) wire[result.next] == lf else false
      { next: result.next + 1, bytes: if (skip) result.bytes else result.bytes.append(byte) }
    }).bytes

  pure def compareBytes(current: Comparison, bytes: List[int], expected: List[int]): Comparison = {
    val end = current.offset + bytes.length()
    if (not(current.matched)) current
    else { ...current, offset: end,
      matched: if (end > expected.length()) false else expected.slice(current.offset, end) == bytes }
  }

  pure def compareByte(current: Comparison, byte: int, expected: List[int]): Comparison = {
    val pending = current.pendingCr
    val bytes = if (pending and byte == lf) [lf]
      else (if (pending) [cr] else []).concat(if (byte == cr) [] else [byte])
    compareBytes({ ...current, pendingCr: byte == cr }, bytes, expected)
  }

  action init = s' = { phase: Prepare, wire: [], reference: [], consumed: 0, largestRead: 0,
    comparison: initialComparison, crcChecked: false, crcValid: false }

  action openLicense(wire: List[int], reference: List[int]): bool = all {
    s.phase == Prepare,
    s' = { ...s, phase: Reading, wire: wire, reference: reference },
  }

  action readChunk(width: int, carryCr: bool): bool = {
    val end = if (s.consumed + width > s.wire.length()) s.wire.length() else s.consumed + width
    all {
      s.phase == Reading,
      end > s.consumed,
      val chunk = s.wire.slice(s.consumed, end)
      val expected = normalized(s.reference)
      val comparison = if (carryCr or not(s.comparison.pendingCr)) s.comparison
        else compareBytes({ ...s.comparison, pendingCr: false }, [cr], expected)
      val observed = if (comparison.matched)
        chunk.foldl(comparison, (current, byte) => compareByte(current, byte, expected))
        else comparison
      s' = { ...s, consumed: end, comparison: observed,
        largestRead: if (chunk.length() > s.largestRead) chunk.length() else s.largestRead },
    }
  }

  action finish(crcValid: bool, flushCr: bool): bool = all {
    s.phase == Reading,
    s.consumed == s.wire.length(),
    val expected = normalized(s.reference)
    val final = if (flushCr and s.comparison.pendingCr) compareBytes(s.comparison, [cr], expected)
      else s.comparison
    val equal = final.matched and final.offset == expected.length()
    s' = { ...s, crcChecked: true, crcValid: crcValid,
      phase: if (not(crcValid)) BadCrc else if (equal) Matched else Different },
  }

  action stopsOnMismatch = all {
    s.phase == Reading and not(s.comparison.matched),
    s' = { ...s, phase: Different },
  }

  action stopped = all { s.phase.in(Set(Matched, Different, BadCrc)), s' = s }

  action step = any {
    {
      nondet wire = Set([], [65], [65, cr], [65, cr, lf, 66], [65, cr, cr, lf], [lf, cr, lf]).oneOf()
      nondet reference = Set([], [65], [65, cr], [65, lf, 66], [65, cr, cr, lf], [lf, lf]).oneOf()
      openLicense(wire, reference)
    },
    { nondet width = 1.to(chunkLimit).oneOf() readChunk(width, true) },
    finish(true, true), finish(false, true), stopped,
  }

  action splitPairWithPolicy(carryCr: bool): bool = match s.phase {
    | Prepare => openLicense([65, cr, lf, 66], [65, lf, 66])
    | Reading =>
        if (s.consumed == s.wire.length()) finish(true, true) else readChunk(2, carryCr)
    | _ => stopped
  }

  action splitPairStep = splitPairWithPolicy(true)
  action normalizesChunksIndependentlyStep = splitPairWithPolicy(false)

  action damagedWithPolicy(drain: bool): bool = match s.phase {
    | Prepare => openLicense([65, cr, lf, 66], [80])
    | Reading =>
        if (not(drain) and not(s.comparison.matched)) stopsOnMismatch
        else if (s.consumed == s.wire.length()) finish(false, true) else readChunk(2, true)
    | _ => stopped
  }

  action damagedLicenseStep = damagedWithPolicy(true)
  action rejectsBeforeCheckingCrcStep = damagedWithPolicy(false)

  val Safety = all {
    s.consumed <= s.wire.length(),
    s.largestRead <= chunkLimit,
    if (s.phase.in(Set(Matched, Different, BadCrc))) all {
      s.consumed == s.wire.length(),
      s.crcChecked,
      s.phase == (if (not(s.crcValid)) BadCrc
        else if (normalized(s.wire) == normalized(s.reference)) Matched else Different),
    } else not(s.crcChecked),
  }
}
