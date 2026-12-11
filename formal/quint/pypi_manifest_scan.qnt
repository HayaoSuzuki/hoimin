module PyPIManifestScan {
  type Entry = { name: int, digest: int }
  type Token = Asset(Entry) | Malformed | BadEncoding | CR | LF | OtherBreak
  type Approval = Unspecified | Approved(List[Token])
  type Result = Unchecked | WrongDigest | InvalidUtf8 | InvalidRows | Ready(Set[Entry])
  type Index = { line: List[Token], afterCr: bool, rowsValid: bool, utf8Valid: bool,
    seen: Set[int], wheels: Set[Entry] }
  type State = { opened: bool, wire: List[Token], approval: Approval, consumed: int,
    largestRead: int, hashed: List[Token], index: Index, result: Result }

  var s: State

  pure val chunkLimit = 3
  pure val wheel = Asset({ name: 1, digest: 7 })
  pure val archive = Asset({ name: 2, digest: 8 })
  pure val other = Asset({ name: 2, digest: 9 })
  pure val initialIndex: Index = { line: [], afterCr: false, rowsValid: true, utf8Valid: true,
    seen: Set(), wheels: Set() }

  pure def delimiter(token: Token): bool = token.in(Set(CR, LF, OtherBreak))
  pure def indexRow(index: Index, line: List[Token], checkOtherNames: bool): Index = {
    if (not(index.rowsValid)) index
    else if (line.length() != 1) { ...index, rowsValid: false }
    else match line[0] {
      | Asset(entry) => {
          val remember = checkOtherNames or entry.name == 1
          if (remember and entry.name.in(index.seen)) { ...index, rowsValid: false }
          else { ...index, seen: if (remember) index.seen.union(Set(entry.name)) else index.seen,
            wheels: if (entry.name == 1) index.wheels.union(Set(entry)) else index.wheels }
        }
      | _ => { ...index, rowsValid: false }
    }
  }

  pure def readToken(index: Index, token: Token, checkOtherNames: bool): Index =
    if (token == BadEncoding) { ...index, utf8Valid: false }
    else if (not(index.utf8Valid and index.rowsValid)) index
    else if (index.afterCr and token == LF) { ...index, afterCr: false }
    else if (delimiter(token)) {
      ...indexRow(index, index.line, checkOtherNames), line: [], afterCr: token == CR,
    }
    else { ...index, line: index.line.append(token), afterCr: false }

  pure def digestMatches(approval: Approval, wire: List[Token]): bool = match approval {
    | Unspecified => true
    | Approved(expected) => wire == expected
  }

  pure def specification(wire: List[Token], approval: Approval): Result =
    if (not(digestMatches(approval, wire))) WrongDigest
    else if (wire.indices().exists(index => wire[index] == BadEncoding)) InvalidUtf8
    else {
      val parts = wire.foldl({ offset: 0, line: [], rows: [] }, (state, token) => {
        val joined = if (state.offset > 0) token == LF and wire[state.offset - 1] == CR else false
        if (joined) { ...state, offset: state.offset + 1 }
        else if (delimiter(token)) { offset: state.offset + 1, line: [], rows: state.rows.append(state.line) }
        else { ...state, offset: state.offset + 1, line: state.line.append(token) }
      })
      val rows = if (parts.line.length() > 0) parts.rows.append(parts.line) else parts.rows
      val listed = rows.foldl(initialIndex, (index, line) => indexRow(index, line, true))
      if (listed.rowsValid) Ready(listed.wheels) else InvalidRows
    }

  action init = s' = { opened: false, wire: [], approval: Unspecified, consumed: 0, largestRead: 0,
    hashed: [], index: initialIndex, result: Unchecked }

  action openManifest(wire: List[Token], approval: Approval): bool = all {
    not(s.opened),
    s' = { ...s, opened: true, wire: wire, approval: approval },
  }

  action readChunk(width: int, keepCr: bool, checkOtherNames: bool): bool = {
    val end = if (s.consumed + width > s.wire.length()) s.wire.length() else s.consumed + width
    all {
      s.opened and s.result == Unchecked,
      end > s.consumed,
      val chunk = s.wire.slice(s.consumed, end)
      val start = if (keepCr) s.index else { ...s.index, afterCr: false }
      s' = { ...s, consumed: end, hashed: s.hashed.concat(chunk),
        largestRead: if (s.largestRead > chunk.length()) s.largestRead else chunk.length(),
        index: chunk.foldl(start, (index, token) => readToken(index, token, checkOtherNames)) },
    }
  }

  action finish(checkOtherNames: bool, digestFirst: bool): bool = all {
    s.opened and s.result == Unchecked and s.consumed == s.wire.length(),
    val indexed = if (s.index.line.length() > 0) indexRow(s.index, s.index.line, checkOtherNames) else s.index
    s' = { ...s, result: if (digestFirst and not(digestMatches(s.approval, s.hashed))) WrongDigest
      else if (not(indexed.utf8Valid)) InvalidUtf8 else if (not(indexed.rowsValid)) InvalidRows
      else Ready(indexed.wheels) },
  }

  action stopsOnMalformed = all {
    s.opened and s.result == Unchecked and not(s.index.rowsValid),
    s' = { ...s, result: InvalidRows },
  }

  action stopped = all { s.result != Unchecked, s' = s }

  action step = any {
    {
      nondet wire = Set([], [wheel], [wheel, CR, LF, archive], [CR, LF, LF],
        [archive, LF, other], [Malformed, LF, BadEncoding, wheel], [archive, OtherBreak, wheel, LF]).oneOf()
      nondet approval = Set(Unspecified, Approved(wire), Approved(wire.append(LF))).oneOf()
      openManifest(wire, approval)
    },
    { nondet width = 1.to(chunkLimit).oneOf() readChunk(width, true, true) },
    finish(true, true), stopped,
  }

  action splitWithPolicy(keepCr: bool): bool =
    if (not(s.opened)) openManifest([wheel, CR, LF, archive], Approved([wheel, CR, LF, archive]))
    else if (s.result != Unchecked) stopped
    else if (s.consumed == s.wire.length()) finish(true, true)
    else readChunk(2, keepCr, true)

  action splitCRLFStep = splitWithPolicy(true)
  action forgetsCRStep = splitWithPolicy(false)

  action malformedWithPolicy(drain: bool, digestFirst: bool): bool =
    if (not(s.opened)) openManifest([Malformed, LF, BadEncoding, wheel], Approved([Malformed, LF, wheel]))
    else if (s.result != Unchecked) stopped
    else if (not(drain) and not(s.index.rowsValid)) stopsOnMalformed
    else if (s.consumed == s.wire.length()) finish(true, digestFirst)
    else readChunk(2, true, true)

  action damagedManifestStep = malformedWithPolicy(true, true)
  action reportsRowBeforeEofStep = malformedWithPolicy(false, true)
  action reportsUtf8BeforeDigestStep = malformedWithPolicy(true, false)

  action ignoresNonwheelDuplicatesStep =
    if (not(s.opened)) openManifest([archive, LF, other], Unspecified)
    else if (s.result != Unchecked) stopped
    else if (s.consumed == s.wire.length()) finish(false, true)
    else readChunk(2, true, false)

  val Safety = all {
    s.consumed <= s.wire.length(),
    s.largestRead <= chunkLimit,
    s.hashed == s.wire.slice(0, s.consumed),
    (s.result != Unchecked) implies
      (s.consumed == s.wire.length() and s.result == specification(s.wire, s.approval)),
  }
}
