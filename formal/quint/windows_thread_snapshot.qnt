module WindowsThreadSnapshot {
  type Reply = Matching | Foreign | ShortMatching | ShortForeign | End | ReadError
  type Outcome = Unprepared | Scanning | Selected | NotFound | Truncated | ReadFailed | Ambiguous
  type State = { script: List[Reply], reads: int, matchesSeen: int, outcome: Outcome }
  var s: State

  pure val found = [Foreign, Matching, Foreign, End, ReadError]
  pure val absent = [Foreign, End]
  pure val readError = [Foreign, ReadError, Matching]
  pure val shortMatch = [ShortMatching, Matching]
  pure val shortForeign = [Foreign, ShortForeign, Matching]
  pure val multiple = [Matching, Foreign, Matching, End]
  pure val candidateError = [Matching, ReadError, End]
  pure val candidateShort = [Matching, ShortForeign, End]

  action init = s' = { script: [], reads: 0, matchesSeen: 0, outcome: Unprepared }

  action prepare(script: List[Reply]): bool = all {
    s.outcome == Unprepared,
    s' = { ...s, script: script, outcome: Scanning },
  }

  pure def entryOutcome(reply: Reply, ignoreSize: bool, ignoreTailError: bool,
      stopAtFirst: bool, reads: int, matchesSeen: int): Outcome =
    match reply {
      | Matching => if (stopAtFirst) Selected
          else if (matchesSeen == 1) Ambiguous else Scanning
      | Foreign => Scanning
      | ShortMatching => if (ignoreSize) Selected else Truncated
      | ShortForeign => if (ignoreSize) Scanning else Truncated
      | End => if (matchesSeen == 1) Selected else NotFound
      | ReadError => if (ignoreTailError and reads > 0) NotFound else ReadFailed
    }

  action read(ignoreSize: bool, ignoreTailError: bool, stopAtFirst: bool): bool = all {
    s.outcome == Scanning,
    s.reads < s.script.length(),
    val reply = s.script.nth(s.reads)
    s' = { ...s, reads: s.reads + 1,
      matchesSeen: s.matchesSeen + (if (reply == Matching) 1 else 0),
      outcome: entryOutcome(reply, ignoreSize, ignoreTailError, stopAtFirst, s.reads, s.matchesSeen) },
  }

  action scenario(script: List[Reply], ignoreSize: bool, ignoreTailError: bool, stopAtFirst: bool): bool =
    if (s.outcome == Unprepared) prepare(script)
    else if (s.outcome == Scanning) read(ignoreSize, ignoreTailError, stopAtFirst)
    else s' = s

  action foundStep = scenario(found, false, false, false)
  action absentStep = scenario(absent, false, false, false)
  action emptyStep = scenario([End], false, false, false)
  action firstErrorStep = scenario([ReadError], false, false, false)
  action tailErrorStep = scenario(readError, false, false, false)
  action shortMatchStep = scenario(shortMatch, false, false, false)
  action shortForeignStep = scenario(shortForeign, false, false, false)
  action multipleStep = scenario(multiple, false, false, false)
  action candidateErrorStep = scenario(candidateError, false, false, false)
  action candidateShortStep = scenario(candidateShort, false, false, false)
  action legacyStep = scenario(multiple, false, false, true)
  action legacyErrorStep = scenario(readError, false, true, false)
  action legacySizeStep = scenario(shortMatch, true, false, false)

  action step = any {
    {
      nondet script = Set(found, absent, readError, shortMatch, shortForeign, multiple,
        candidateError, candidateShort, [End], [ReadError]).oneOf()
      prepare(script)
    },
    read(false, false, false),
  }

  val Safety = all {
    s.reads <= s.script.length(),
    s.outcome == Selected implies s.matchesSeen == 1 and s.script.nth(s.reads - 1) == End,
    s.outcome == NotFound implies s.matchesSeen == 0 and s.script.nth(s.reads - 1) == End,
    s.outcome == Ambiguous implies s.matchesSeen == 2 and s.script.nth(s.reads - 1) == Matching,
    s.outcome == ReadFailed implies s.script.nth(s.reads - 1) == ReadError,
    s.outcome == Truncated implies
      s.script.nth(s.reads - 1).in(Set(ShortMatching, ShortForeign)),
  }
}
