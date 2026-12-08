// Admission and file authority before the report archive reader returns a result.
module ReportArchiveInputModel {
  import ReportArchiveProfile.* from "./report_archive_profile"
  const FRAME_LIMIT: int

  type Prefix = PlainBytes | ZstdMagic | SkippableMagic
  type Format = Unselected | CompressedJsonl
  type Entry = { id: int, regular: bool, prefix: Prefix, zstdSuffix: bool, claimsHoimin: bool }
  // BrokenHeader is a refused boundary before the decoder admits a data frame.
  type Frame = Data | Empty | Skippable | DictionaryRequired | BrokenHeader
  type Phase = Initial | Selected | Opened | Reading | Validating | Finished
  type Error = NonRegular | UnsupportedFormat | TooManyFrames | UnsupportedDictionary |
    InvalidArchive | NoDataFrame | InvalidJsonl
  type Outcome = Pending | Rejected(Error) | Accepted
  type State = { phase: Phase, path: Entry, opened: Entry, format: Format,
    checkedFile: int, framesSeen: int, sawData: bool, hasDecodedBytes: bool,
    archiveComplete: bool, outcome: Outcome }

  var s: State

  pure val productionFrameLimit = maxFrames

  pure def hasFrameCredit(seen: int, limit: int): bool = seen < limit

  pure val plain: Entry = { id: 1, regular: true, prefix: PlainBytes,
    zstdSuffix: false, claimsHoimin: false }
  pure val external = { ...plain, id: 2, prefix: ZstdMagic }
  pure val imitator = { ...external, id: 3, zstdSuffix: true, claimsHoimin: true }
  pure val leadingSkippable = { ...external, id: 4, prefix: SkippableMagic }
  pure val mislabeledPlain = { ...plain, id: 5, zstdSuffix: true, claimsHoimin: true }
  pure val nonRegular = { ...imitator, id: 6, regular: false }

  action init = s' = { phase: Initial, path: plain, opened: plain, format: Unselected,
    checkedFile: 0, framesSeen: 0, sawData: false, hasDecodedBytes: false,
    archiveComplete: false, outcome: Pending }

  action selectInput(entry: Entry): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Selected, path: entry },
  }

  action open = all {
    s.phase == Selected,
    s' = if (s.path.regular) { ...s, phase: Opened, opened: s.path }
      else { ...s, phase: Finished, outcome: Rejected(NonRegular) },
  }

  action probe = all {
    s.phase == Opened,
    s' = if (s.opened.prefix == PlainBytes)
      { ...s, phase: Finished, outcome: Rejected(UnsupportedFormat) }
    else { ...s, phase: Reading, format: CompressedJsonl },
  }

  // One alternate route suffices to check that a path substitution cannot
  // change the handle used for the probe or the validation pass.
  action replacePath = all {
    s.phase.in(Set(Opened, Reading, Validating)) and s.path.id == s.opened.id,
    s' = { ...s, path: if (s.opened.id == plain.id) external else plain },
  }

  pure def firstFrameMatches(prefix: Prefix, frame: Frame): bool =
    if (prefix == SkippableMagic) frame == Skippable or frame == BrokenHeader
    else frame != Skippable

  action nextFrame(frame: Frame): bool = all {
    s.phase == Reading and s.format == CompressedJsonl,
    s.framesSeen > 0 or firstFrameMatches(s.opened.prefix, frame),
    val charged = { ...s, framesSeen: s.framesSeen + 1 }
    s' = if (not(hasFrameCredit(s.framesSeen, FRAME_LIMIT)))
      { ...s, phase: Finished, outcome: Rejected(TooManyFrames) }
    else if (frame == DictionaryRequired)
      { ...charged, phase: Finished, outcome: Rejected(UnsupportedDictionary) }
    else if (frame == BrokenHeader)
      { ...charged, phase: Finished, outcome: Rejected(InvalidArchive) }
    else { ...charged, sawData: s.sawData or frame.in(Set(Data, Empty)),
      hasDecodedBytes: s.hasDecodedBytes or frame == Data },
  }

  // EOF consumes no frame credit. An empty data frame can reach clean EOF.
  action finishArchive: bool = all {
    s.phase == Reading and s.framesSeen > 0,
    s' = if (s.sawData) { ...s, phase: Validating, archiveComplete: true }
      else { ...s, phase: Finished, outcome: Rejected(NoDataFrame) },
  }

  // Parsing a complete malformed line can stop the read before archive EOF.
  action rejectJsonlBeforeEof: bool = all {
    s.phase == Reading and s.hasDecodedBytes,
    s' = { ...s, phase: Finished, checkedFile: s.opened.id, outcome: Rejected(InvalidJsonl) },
  }

  // Successful validation requires report bytes. Content validity itself
  // depends on the JSONL consumer and is supplied to this model.
  action validateJsonl(valid: bool, reopenPath: bool): bool = all {
    s.phase == Validating,
    s' = { ...s, phase: Finished,
      checkedFile: if (reopenPath) s.path.id else s.opened.id,
      outcome: if (valid and s.hasDecodedBytes) Accepted
        else Rejected(InvalidJsonl) },
  }

  pure val entries = Set(plain, external, imitator, leadingSkippable, mislabeledPlain, nonRegular)
  pure val frames = Set(Data, Empty, Skippable, DictionaryRequired, BrokenHeader)

  action step = {
    nondet entry = entries.oneOf()
    nondet frame = frames.oneOf()
    any { selectInput(entry), open, probe, replacePath, nextFrame(frame),
      finishArchive, rejectJsonlBeforeEof, validateJsonl(true, false), validateJsonl(false, false) }
  }

  action substituteAfterProbe(reopenPath: bool): bool = any {
    selectInput(imitator), open, probe,
    all { s.phase == Reading, replacePath },
    all { s.path.id != s.opened.id and not(s.sawData), nextFrame(Data) },
    all { s.path.id != s.opened.id and s.sawData, finishArchive },
    all { s.path.id != s.opened.id, validateJsonl(true, reopenPath) },
  }

  action boundFileStep = substituteAfterProbe(false)
  action reopenPathStep = substituteAfterProbe(true)

  action frameLimitStep = any {
    selectInput(leadingSkippable), open, probe, nextFrame(Skippable),
  }

  action dictionaryStep = any {
    selectInput(imitator), open, probe, nextFrame(DictionaryRequired),
  }

  action corruptImitatorStep = any {
    selectInput(imitator), open, probe,
    all { not(s.sawData), nextFrame(Data) },
    all { s.sawData, nextFrame(BrokenHeader) },
  }

  action malformedLineStep = any {
    selectInput(external), open, probe,
    all { not(s.hasDecodedBytes), nextFrame(Data) },
    rejectJsonlBeforeEof,
  }

  action emptyReportStep = any {
    selectInput(external), open, probe,
    all { s.framesSeen == 0, nextFrame(Empty) },
    finishArchive, validateJsonl(true, false),
  }

  val rejectsImitator = s.opened.claimsHoimin and s.outcome == Rejected(InvalidArchive)
  val acceptsWellFormedExternal = s.opened.id == external.id and s.outcome == Accepted
  val rejectsFrameFlood = s.outcome == Rejected(TooManyFrames)
  val rejectsDictionary = s.outcome == Rejected(UnsupportedDictionary)
  val validatesBoundFile = s.path.id != s.opened.id and s.outcome == Accepted

  val Safety = all {
    (s.outcome != Pending) == (s.phase == Finished),
    s.framesSeen >= 0 and s.framesSeen <= FRAME_LIMIT,
    (s.format == CompressedJsonl) implies (s.opened.regular and s.opened.prefix != PlainBytes),
    (s.checkedFile != 0) implies s.checkedFile == s.opened.id,
    (s.checkedFile != 0) implies (s.phase == Finished and s.format == CompressedJsonl),
    (s.outcome == Rejected(InvalidJsonl)) implies (s.archiveComplete or s.hasDecodedBytes),
    s.hasDecodedBytes implies s.sawData,
    s.archiveComplete implies (s.phase.in(Set(Validating, Finished)) and s.sawData),
    (s.outcome == Rejected(NoDataFrame)) implies (not(s.sawData) and not(s.archiveComplete)),
    (s.outcome == Rejected(TooManyFrames)) implies s.framesSeen == FRAME_LIMIT,
    (s.outcome == Accepted) implies all {
      s.archiveComplete, s.checkedFile == s.opened.id,
      s.format == CompressedJsonl, s.hasDecodedBytes,
    },
  }
}

// Three credits expose the exact-fit, overflow, and mixed-frame cases to TLC.
module ReportArchiveInput { import ReportArchiveInputModel(FRAME_LIMIT = 3).* }
