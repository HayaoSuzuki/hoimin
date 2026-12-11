module SmokeManifestScan {
  type Phase = Prepare | Reading | Accepted | WrongDigest | MissingRow | ReadError
  type Scan = { prefix: int, listed: bool }
  type State = { phase: Phase, source: List[int], approved: List[int],
    offset: int, largestRead: int, hashed: List[int], scan: Scan }

  var s: State

  pure val row = [5, 6]
  pure val chunkLimit = 3
  pure def delimiter(byte: int): bool = byte.in(Set(0, 1))
  pure val initialScan = { prefix: 0, listed: false }

  pure def scanByte(state: Scan, byte: int): Scan =
    if (state.listed) state
    else if (delimiter(byte)) { prefix: 0, listed: state.prefix == row.length() }
    else if (state.prefix < 0 or state.prefix == row.length()) { ...state, prefix: -1 }
    else { ...state, prefix: if (row[state.prefix] == byte) state.prefix + 1 else -1 }

  pure def containsRow(source: List[int]): bool = 0.to(source.length()).exists(start => {
    val end = start + row.length()
    if (end > source.length()) false
    else all {
      source.slice(start, end) == row,
      if (start == 0) true else delimiter(source[start - 1]),
      if (end == source.length()) true else delimiter(source[end]),
    }
  })

  action init = s' = { phase: Prepare, source: [], approved: [],
    offset: 0, largestRead: 0, hashed: [], scan: initialScan }

  action openManifest(source: List[int], approved: List[int]): bool = all {
    s.phase == Prepare,
    s' = { ...s, phase: Reading, source: source, approved: approved },
  }

  action readChunk(width: int, hashAfterMatch: bool, carryPrefix: bool): bool = {
    val end = if (s.offset + width > s.source.length()) s.source.length() else s.offset + width
    all {
      s.phase == Reading,
      end > s.offset,
      val chunk = s.source.slice(s.offset, end)
      val start = if (carryPrefix) s.scan else { ...s.scan, prefix: 0 }
      s' = { ...s, offset: end, scan: chunk.foldl(start, (cursor, byte) => scanByte(cursor, byte)),
        largestRead: if (s.largestRead > chunk.length()) s.largestRead else chunk.length(),
        hashed: if (hashAfterMatch or not(s.scan.listed)) s.hashed.concat(chunk) else s.hashed },
    }
  }

  action finish(requireDigest: bool): bool = all {
    s.phase == Reading,
    s.offset == s.source.length(),
    val listed = s.scan.listed or s.scan.prefix == row.length()
    s' = { ...s, phase: if (requireDigest and s.hashed != s.approved) WrongDigest
      else if (listed) Accepted else MissingRow },
  }

  action failRead = all { s.phase == Reading, s' = { ...s, phase: ReadError } }
  action stopped = all { s.phase.in(Set(Accepted, WrongDigest, MissingRow, ReadError)), s' = s }

  action step = any {
    {
      nondet source = Set([], [5, 6], [5, 6, 0, 7], [5, 0, 6], [5, 6, 7],
        [7, 0, 1, 5, 6], [5, 7, 1, 5, 6, 1, 7]).oneOf()
      nondet same = Set(true, false).oneOf()
      openManifest(source, if (same) source else source.append(8))
    },
    { nondet width = 1.to(chunkLimit).oneOf() readChunk(width, true, true) },
    finish(true), failRead, stopped,
  }

  action splitRowWithPolicy(carryPrefix: bool): bool = match s.phase {
    | Prepare => openManifest([7, 0, 1, 5, 6], [7, 0, 1, 5, 6])
    | Reading => if (s.offset == s.source.length()) finish(true) else readChunk(1, true, carryPrefix)
    | _ => stopped
  }

  action splitRowStep = splitRowWithPolicy(true)
  action resetsPrefixAtBoundaryStep = splitRowWithPolicy(false)

  action changedTailWithPolicy(hashAfterMatch: bool, requireDigest: bool): bool = match s.phase {
    | Prepare => openManifest([5, 6, 0, 7], [5, 6, 0, 8])
    | Reading => if (s.offset == s.source.length()) finish(requireDigest) else readChunk(3, hashAfterMatch, true)
    | _ => stopped
  }

  action changedTailStep = changedTailWithPolicy(true, true)
  action stopsHashingAfterMatchStep = changedTailWithPolicy(false, true)
  action trustsListedRowStep = changedTailWithPolicy(true, false)

  val Safety = all {
    s.offset <= s.source.length(),
    s.largestRead <= chunkLimit,
    s.hashed == s.source.slice(0, s.offset),
    if (s.phase.in(Set(Accepted, WrongDigest, MissingRow))) all {
      s.offset == s.source.length(),
      s.phase == (if (s.source != s.approved) WrongDigest
        else if (containsRow(s.source)) Accepted else MissingRow),
    } else true,
  }
}
