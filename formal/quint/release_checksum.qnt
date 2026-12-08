// Rows carry a representative filename and digest, or a syntax error. The
// Lean model checks the raw text grammar. PyPI checks all row syntax before
// comparing the wheel inventory and then its digests.
module ReleaseChecksum {
  type Entry = { name: int, digest: int }
  type Row = Valid(Entry) | Malformed
  type Formatting = CanonicalLF | AlternateBreaks | NoFinalBreak
  type Manifest = Missing | Undecodable | Text({ rows: List[Row], formatting: Formatting })
  type Phase = Idle | Reading | CheckingWheels | Done
  type PyPIResult = Unobserved | Unreadable | InvalidRows | WrongInventory | WrongDigest | Accepted
  type Variant = Exact | Reordered | Reencoded | Unterminated | ExtraNonwheel |
    ChangedNonwheel | DuplicateNonwheel | MalformedNonwheel | ExtraWheel |
    MissingWheel | ChangedWheel | AbsentFile | DecodeFailure
  type State = { phase: Phase, manifest: Manifest, githubAccepted: bool,
    rows: List[Row], readCount: int, parsed: Set[Entry], measured: Set[Entry], pypi: PyPIResult }

  var s: State

  pure val wheelNames = Set(1, 2, 3, 5)
  pure val canonicalRows = [Valid({ name: 1, digest: 1 }), Valid({ name: 2, digest: 2 }),
    Valid({ name: 3, digest: 3 }), Valid({ name: 4, digest: 4 })]
  pure val baselineWheels = Set({ name: 1, digest: 1 }, { name: 2, digest: 2 }, { name: 3, digest: 3 })
  pure val badWheels = baselineWheels.exclude(Set({ name: 1, digest: 1 })).union(Set({ name: 1, digest: 0 }))
  pure val canonical = Text({ rows: canonicalRows, formatting: CanonicalLF })
  pure val extra = Valid({ name: 6, digest: 0 })
  pure val archive = Valid({ name: 4, digest: 4 })

  pure def withRows(rows: List[Row]): Manifest = Text({ rows: rows, formatting: CanonicalLF })

  pure def manifestFor(example: Variant): Manifest = match example {
    | Exact => canonical
    | Reordered => withRows([canonicalRows.nth(3), canonicalRows.nth(0), canonicalRows.nth(1), canonicalRows.nth(2)])
    | Reencoded => Text({ rows: canonicalRows, formatting: AlternateBreaks })
    | Unterminated => Text({ rows: canonicalRows, formatting: NoFinalBreak })
    | ExtraNonwheel => withRows(canonicalRows.append(extra))
    | ChangedNonwheel => withRows(canonicalRows.replaceAt(3, Valid({ name: 4, digest: 0 })))
    | DuplicateNonwheel => withRows(canonicalRows.append(archive))
    | MalformedNonwheel => withRows(canonicalRows.append(Malformed))
    | ExtraWheel => withRows(canonicalRows.append(Valid({ name: 5, digest: 5 })))
    | MissingWheel => withRows([canonicalRows.nth(1), canonicalRows.nth(2), archive])
    | ChangedWheel => withRows(canonicalRows.replaceAt(0, Valid({ name: 1, digest: 0 })))
    | AbsentFile => Missing
    | DecodeFailure => Undecodable
  }

  pure val initial: State = { phase: Idle, manifest: Missing, githubAccepted: false,
    rows: [], readCount: 0, parsed: Set(), measured: Set(), pypi: Unobserved }

  action init = s' = initial

  action begin(input: Manifest, measured: Set[Entry]): bool = all {
    s.phase == Idle,
    val base = { ...initial, manifest: input, measured: measured, githubAccepted: input == canonical }
    s' = match input {
      | Text(content) => { ...base, phase: Reading, rows: content.rows }
      | _ => { ...base, phase: Done, pypi: Unreadable }
    },
  }

  pure def nameSet(entries: Set[Entry]): Set[int] = entries.map(entry => entry.name)
  pure def wheels(entries: Set[Entry]): Set[Entry] = entries.filter(entry => wheelNames.contains(entry.name))
  pure def expectedWheelResult(entries: Set[Entry], measured: Set[Entry]): PyPIResult =
    if (nameSet(wheels(entries)) != nameSet(measured)) WrongInventory
    else if (not(measured.subseteq(wheels(entries)))) WrongDigest
    else Accepted

  action nextRow(skipNonwheel: bool): bool = all {
    s.phase == Reading and s.readCount < s.rows.length(),
    val advanced = { ...s, readCount: s.readCount + 1 }
    s' = match s.rows.nth(s.readCount) {
      | Malformed => if (skipNonwheel) advanced else { ...s, phase: Done, pypi: InvalidRows }
      | Valid(entry) =>
        if (skipNonwheel and not(wheelNames.contains(entry.name))) advanced
        else if (nameSet(s.parsed).contains(entry.name)) { ...s, phase: Done, pypi: InvalidRows }
        else { ...advanced, parsed: s.parsed.union(Set(entry)) }
    },
  }

  action endRows = all {
    s.phase == Reading and s.readCount == s.rows.length(),
    s' = { ...s, phase: CheckingWheels },
  }

  action checkWheels = all {
    s.phase == CheckingWheels,
    s' = { ...s, phase: Done, pypi: expectedWheelResult(s.parsed, s.measured) },
  }

  pure def entries(rows: List[Row]): Set[Entry] = rows.indices().fold(Set(), (acc, index) =>
    match rows.nth(index) { | Malformed => acc | Valid(entry) => acc.union(Set(entry)) })

  pure def specification(input: Manifest, measured: Set[Entry]): PyPIResult = match input {
    | Text(content) => {
      val listed = entries(content.rows)
      if (content.rows.length() != nameSet(listed).size()) InvalidRows
      else expectedWheelResult(listed, measured)
    }
    | _ => Unreadable
  }

  action progress(skipNonwheel: bool): bool =
    if (s.phase == Reading and s.readCount < s.rows.length()) nextRow(skipNonwheel)
    else any { endRows, checkWheels }

  action step = {
    nondet example = Set(Exact, Reordered, Reencoded, Unterminated, ExtraNonwheel, ChangedNonwheel,
      DuplicateNonwheel, MalformedNonwheel, ExtraWheel, MissingWheel, ChangedWheel, AbsentFile, DecodeFailure).oneOf()
    nondet measured = Set(baselineWheels, badWheels).oneOf()
    any { begin(manifestFor(example), measured), progress(false) }
  }

  action scenario(example: Variant): bool =
    if (s.phase == Idle) begin(manifestFor(example), baselineWheels) else progress(false)

  action canonicalStep = scenario(Exact)
  action reorderedStep = scenario(Reordered)
  action nonwheelDigestStep = scenario(ChangedNonwheel)
  action duplicateNonwheelStep = scenario(DuplicateNonwheel)
  action malformedNonwheelStep = scenario(MalformedNonwheel)

  action skipsNonwheelValidationStep =
    if (s.phase == Idle) begin(manifestFor(DuplicateNonwheel), baselineWheels) else progress(true)

  val Safety = all {
    (s.phase != Idle) implies (s.githubAccepted == (s.manifest == canonical)),
    (s.phase == Done) implies s.pypi == specification(s.manifest, s.measured),
    (s.pypi == Accepted) implies (nameSet(wheels(s.parsed)) == nameSet(s.measured)
      and s.measured.subseteq(wheels(s.parsed))),
  }
}
