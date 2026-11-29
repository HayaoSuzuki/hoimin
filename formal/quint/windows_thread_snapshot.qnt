module WindowsThreadSnapshot {
  type Reply = Matching | Foreign | ShortMatching | ShortForeign | End | ReadError
  type Outcome = Unprepared | Scanning | Selected | NotFound | Truncated | ReadFailed
  type State = { script: List[Reply], reads: int, outcome: Outcome }
  var s: State

  pure val found = [Foreign, Matching, ReadError]
  pure val absent = [Foreign, End]
  pure val readError = [Foreign, ReadError, Matching]
  pure val shortMatch = [ShortMatching, Matching]
  pure val shortForeign = [Foreign, ShortForeign, Matching]

  action init = s' = { script: [], reads: 0, outcome: Unprepared }

  action prepare(script: List[Reply]): bool = all {
    s.outcome == Unprepared,
    s' = { ...s, script: script, outcome: Scanning },
  }

  pure def entryOutcome(reply: Reply, ignoreSize: bool, ignoreTailError: bool, reads: int): Outcome =
    match reply {
      | Matching => Selected
      | Foreign => Scanning
      | ShortMatching => if (ignoreSize) Selected else Truncated
      | ShortForeign => if (ignoreSize) Scanning else Truncated
      | End => NotFound
      | ReadError => if (ignoreTailError and reads > 0) NotFound else ReadFailed
    }

  action read(ignoreSize: bool, ignoreTailError: bool): bool = all {
    s.outcome == Scanning,
    s.reads < s.script.length(),
    s' = { ...s, reads: s.reads + 1,
      outcome: entryOutcome(s.script.nth(s.reads), ignoreSize, ignoreTailError, s.reads) },
  }

  action scenario(script: List[Reply], ignoreSize: bool, ignoreTailError: bool): bool =
    if (s.outcome == Unprepared) prepare(script)
    else if (s.outcome == Scanning) read(ignoreSize, ignoreTailError)
    else s' = s

  action foundStep = scenario(found, false, false)
  action absentStep = scenario(absent, false, false)
  action emptyStep = scenario([End], false, false)
  action firstErrorStep = scenario([ReadError], false, false)
  action tailErrorStep = scenario(readError, false, false)
  action shortMatchStep = scenario(shortMatch, false, false)
  action shortForeignStep = scenario(shortForeign, false, false)
  action legacyStep = scenario(readError, false, true)
  action legacySizeStep = scenario(shortMatch, true, false)

  action step = any {
    {
      nondet script = Set(found, absent, readError, shortMatch, shortForeign, [End], [ReadError]).oneOf()
      prepare(script)
    },
    read(false, false),
  }

  val Safety = all {
    s.reads <= s.script.length(),
    s.outcome == Selected implies s.script.nth(s.reads - 1) == Matching,
    s.outcome == NotFound implies s.script.nth(s.reads - 1) == End,
    s.outcome == ReadFailed implies s.script.nth(s.reads - 1) == ReadError,
    s.outcome == Truncated implies
      s.script.nth(s.reads - 1).in(Set(ShortMatching, ShortForeign)),
  }
}
