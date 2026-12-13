// Storage boundary around the existing JSONL report validator.
module ReportArchiveModel {
  const ACCEPT_VALID_PREFIX: bool
  import ReportArchiveProfile.* from "./report_archive_profile"

  type Encoding = Plain | Zstd
  type Report = Usable | Unusable | InvalidReport
  type End = CleanEof | TruncatedFrame | CorruptFrame | TrailingGarbage | ChangedFile
  // The requested window comes from the header. The byte count represents
  // output observed during decoding, independently of any declared content size.
  type Frame = { window: int, outputBytes: int }
  type Archive = { regular: bool, encoding: Encoding, storedSize: int, frames: List[Frame],
    jsonl: int, encodingVariant: int, report: Report, reviewConfigValid: bool, end: End }
  type Reader = Progress | Review
  type Phase = Initial | EncodingReport | Available | Reading | DecodingFrame | Finished
  type Export = External | ExportPending | ExportSaved | ExportFailed
  type ReadError = NonRegular | UnsupportedEncoding | StoredLimit | WindowLimit | DecodedLimit |
    BadEnd | BadReport | ReviewUnusable
  type Disposition = Pending | Rejected(ReadError) | ProgressRead(Report) | ReviewRead((Encoding, int, int))
  type State = { phase: Phase, archive: Archive, exportStatus: Export, reader: Reader,
    nextFrame: int, observedBytes: int, result: Disposition }

  var s: State

  pure val windowLimit = window
  pure val reviewLimit = reviewBytes
  pure val progressLimit = progressBytes

  // Exponents above the supported window log need only a value past the cap.
  // This keeps those descriptors within TLC's integer range.
  pure def descriptorWindowForAdmission(descriptor: int): int = {
    val exponent = 10 + descriptor / 8
    if (exponent > 23) windowLimit + 1
    else {
      val base = 1.to(exponent).fold(1, (power, _) => power * 2)
      base + (base / 8) * (descriptor % 8)
    }
  }

  pure def byteLimit(reader: Reader): int = if (reader == Review) reviewLimit else progressLimit

  pure def withinStoredLimit(archive: Archive, reader: Reader): bool =
    archive.storedSize <= byteLimit(reader)

  pure def decodedSize(archive: Archive): int = if (archive.encoding == Plain) archive.storedSize
    else archive.frames.foldl(0, (total, frame) => total + frame.outputBytes)

  pure def withinWindows(archive: Archive): bool =
    archive.frames.foldl(true, (fits, frame) => fits and frame.window <= windowLimit)

  // jsonl is an exact byte identity, including whitespace. The encoding variant
  // distinguishes different Zstd representations of those same bytes.
  pure val plain: Archive = { regular: true, encoding: Plain, storedSize: 4096,
    frames: List(), jsonl: 1, encodingVariant: 0, report: Usable,
    reviewConfigValid: true, end: CleanEof }
  pure val smallFrame: Frame = { window: 4096, outputBytes: 4096 }
  pure val compressed = { ...plain, encoding: Zstd, storedSize: 1400, frames: List(smallFrame) }
  pure val reviewBoundary = { ...compressed, storedSize: 2 * mib, jsonl: 2,
    frames: List({ window: windowLimit, outputBytes: reviewLimit }) }
  pure val reviewStoredBoundary = { ...reviewBoundary, storedSize: reviewLimit, encodingVariant: 1 }
  pure val storedOverLimit = { ...reviewStoredBoundary, storedSize: reviewLimit + 1, encodingVariant: 2 }
  pure val expansionOverLimit = { ...reviewBoundary, jsonl: 3,
    frames: List({ window: windowLimit, outputBytes: reviewLimit + 1 }) }
  pure val invalid = { ...compressed, jsonl: 4, report: InvalidReport }
  pure val unusable = { ...compressed, jsonl: 5, report: Unusable }
  pure val projectedReport = { ...compressed, jsonl: 6, reviewConfigValid: false }
  pure val progressBoundary = { ...reviewBoundary, storedSize: 8 * mib, jsonl: 8,
    frames: List({ window: windowLimit, outputBytes: progressLimit }) }
  pure val progressStoredBoundary = { ...progressBoundary, storedSize: progressLimit,
    encodingVariant: 1 }
  pure val progressStoredOver = { ...compressed, storedSize: progressLimit + 1, encodingVariant: 3 }
  pure val twoFrameExpansion = { ...progressBoundary, jsonl: 9, frames: List(
    { window: windowLimit, outputBytes: progressLimit - 1 },
    smallFrame,
  ) }
  pure val largeWindow = { ...compressed, encodingVariant: 2,
    frames: List({ ...smallFrame, window: 2 * windowLimit }) }
  pure val laterLargeWindow = { ...compressed, jsonl: 10, storedSize: 2800,
    frames: List(smallFrame, { ...smallFrame, window: 2 * windowLimit }) }
  pure val twoFrames = { ...laterLargeWindow, frames: List(smallFrame, smallFrame),
    encodingVariant: 1 }
  pure val descriptorAtLimit = { ...twoFrames, encodingVariant: 4,
    frames: List(smallFrame, { ...smallFrame, window: descriptorWindowForAdmission(104) }) }
  pure val descriptorPastLimit = { ...twoFrames, encodingVariant: 5,
    frames: List(smallFrame, { ...smallFrame, window: descriptorWindowForAdmission(105) }) }

  pure def storedIdentity(archive: Archive): (Encoding, int, int) =
    (archive.encoding, archive.jsonl, archive.encodingVariant)

  pure def progressIdentical(left: Archive, right: Archive): bool = all {
    left.regular and right.regular,
    left.encoding == Zstd and right.encoding == Zstd,
    left.end == CleanEof and right.end == CleanEof,
    withinStoredLimit(left, Progress) and withinStoredLimit(right, Progress),
    withinWindows(left) and withinWindows(right),
    decodedSize(left) <= progressLimit, decodedSize(right) <= progressLimit,
    left.jsonl == right.jsonl,
  }

  action init = s' = { phase: Initial, archive: plain, exportStatus: External,
    reader: Progress, nextFrame: 0, observedBytes: 0, result: Pending }

  action startExport(report: Report): bool = all {
    s.phase == Initial and report != InvalidReport,
    s' = { ...s, phase: EncodingReport, exportStatus: ExportPending,
      archive: { ...(if (report == Usable) compressed else unusable), end: TruncatedFrame } },
  }

  action finishExport(sealed: bool): bool = all {
    s.phase == EncodingReport,
    s' = { ...s, phase: Available, exportStatus: if (sealed) ExportSaved else ExportFailed,
      archive: if (sealed) { ...s.archive, end: CleanEof } else s.archive },
  }

  action openExisting(archive: Archive): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Available, archive: archive },
  }

  action beginRead(reader: Reader): bool = all {
    s.phase == Available,
    s' = if (not(s.archive.regular))
      { ...s, reader: reader, phase: Finished, result: Rejected(NonRegular) }
    else if (s.archive.encoding != Zstd)
      { ...s, reader: reader, phase: Finished, result: Rejected(UnsupportedEncoding) }
    else if (not(withinStoredLimit(s.archive, reader)))
      { ...s, reader: reader, phase: Finished, result: Rejected(StoredLimit) }
    else { ...s, reader: reader, phase: Reading },
  }

  val hasNextFrame = s.nextFrame < s.archive.frames.length()

  // Only an admitted frame may enter the decoder and allocate its window.
  action admitFrame(ignoreWindow: bool): bool = all {
    s.phase == Reading and hasNextFrame,
    s' = if (ignoreWindow or s.archive.frames.nth(s.nextFrame).window <= windowLimit)
      { ...s, phase: DecodingFrame }
    else { ...s, phase: Finished, result: Rejected(WindowLimit) },
  }

  action decodeFrame = all {
    s.phase == DecodingFrame,
    val limit = byteLimit(s.reader)
    val outputBytes = s.archive.frames.nth(s.nextFrame).outputBytes
    // A one-byte probe distinguishes an exact fit from excess. Its byte is
    // never passed to JSONL validation, nor is the remainder decoded.
    s' = if (outputBytes > limit - s.observedBytes)
      { ...s, phase: Finished, observedBytes: limit + 1, result: Rejected(DecodedLimit) }
    else { ...s, phase: Reading, nextFrame: s.nextFrame + 1,
      observedBytes: s.observedBytes + outputBytes },
  }

  pure def validateDecoded(archive: Archive, reader: Reader): Disposition =
    if (archive.report == InvalidReport) Rejected(BadReport)
    else if (reader == Progress) ProgressRead(archive.report)
    else if (not(archive.reviewConfigValid)) Rejected(BadReport)
    else if (archive.report == Unusable) Rejected(ReviewUnusable)
    else ReviewRead(storedIdentity(archive))

  // The report validator may see run_finished before the decoder proves EOF.
  action finishRead = all {
    s.phase == Reading and not(hasNextFrame),
    s' = { ...s, phase: Finished,
      result: if (s.archive.end != CleanEof and
          (not(ACCEPT_VALID_PREFIX) or s.archive.end == ChangedFile)) Rejected(BadEnd)
        else validateDecoded(s.archive, s.reader) },
  }

  pure val inputCases = Set(plain, compressed, reviewStoredBoundary, reviewBoundary,
    expansionOverLimit, storedOverLimit,
    { ...compressed, regular: false },
    { ...compressed, end: TruncatedFrame }, { ...compressed, end: CorruptFrame },
    { ...compressed, end: TrailingGarbage }, { ...compressed, end: ChangedFile },
    invalid, unusable, projectedReport, progressBoundary, progressStoredBoundary,
    progressStoredOver, twoFrames, twoFrameExpansion, largeWindow, laterLargeWindow,
    descriptorAtLimit, descriptorPastLimit)

  action step = {
    nondet input = inputCases.oneOf()
    nondet reader = Set(Progress, Review).oneOf()
    any { openExisting(input), startExport(Usable), startExport(Unusable),
      finishExport(true), readStep(reader) }
  }

  action readStep(reader: Reader): bool = any {
    beginRead(reader), admitFrame(false), decodeFrame, finishRead,
  }

  action exportScenario(sealed: bool): bool = any {
    startExport(Usable), finishExport(sealed), readStep(Progress),
  }

  action savedExportStep = exportScenario(true)
  action interruptedExportStep = exportScenario(false)

  action readScenario(input: Archive, reader: Reader): bool = any {
    openExisting(input), readStep(reader),
  }

  action reviewBoundaryStep = readScenario(reviewBoundary, Review)
  action reviewExpansionStep = readScenario(expansionOverLimit, Review)
  action corruptTailStep = readScenario({ ...compressed, end: CorruptFrame }, Progress)
  action progressExpansionStep = readScenario(twoFrameExpansion, Progress)
  action laterLargeWindowStep = readScenario(laterLargeWindow, Progress)
  action descriptorAtLimitStep = readScenario(descriptorAtLimit, Progress)
  action descriptorPastLimitStep = readScenario(descriptorPastLimit, Progress)
  action allowLargeWindowStep = any {
    openExisting(laterLargeWindow), beginRead(Progress), admitFrame(true), decodeFrame, finishRead,
  }

  val savedExport = s.exportStatus == ExportSaved
  val failedExport = s.exportStatus == ExportFailed and s.result == Rejected(BadEnd)
  val plainRejected = s.archive.encoding == Plain and s.result == Rejected(UnsupportedEncoding)
  val progressReadsZstd = s.archive.encoding == Zstd and s.result == ProgressRead(Usable)
  val reviewAcceptsLimit = decodedSize(s.archive) == reviewLimit and
    s.result == ReviewRead(storedIdentity(s.archive))
  val reviewRejectsExpansion = s.result == Rejected(DecodedLimit)
  val progressAcceptsReviewOversize = decodedSize(s.archive) > reviewLimit and
    s.result == ProgressRead(Usable)
  val truncationRejected = s.archive.end == TruncatedFrame and s.result == Rejected(BadEnd)
  val badTailRejected = s.archive.end.in(Set(CorruptFrame, TrailingGarbage, ChangedFile)) and
    s.result == Rejected(BadEnd)
  val rejectsLaterWindow = s.nextFrame > 0 and s.result == Rejected(WindowLimit)
  val rejectsCumulativeExpansion = s.nextFrame > 0 and s.result == Rejected(DecodedLimit)

  val Safety = all {
    (s.result != Pending) == (s.phase == Finished),
    (s.exportStatus == ExportSaved) implies (s.archive.encoding == Zstd and s.archive.end == CleanEof),
    (s.exportStatus == ExportFailed) implies s.archive.end == TruncatedFrame,
    s.nextFrame >= 0 and s.nextFrame <= s.archive.frames.length(),
    s.observedBytes <= byteLimit(s.reader) + 1,
    (s.observedBytes > byteLimit(s.reader)) iff (s.result == Rejected(DecodedLimit)),
    (s.phase == DecodingFrame) implies (withinStoredLimit(s.archive, s.reader) and
      hasNextFrame and s.archive.frames.nth(s.nextFrame).window <= windowLimit),
    match s.result {
      | ProgressRead(disposition) => all {
        s.reader == Progress, s.archive.regular, s.archive.encoding == Zstd, s.archive.end == CleanEof,
        disposition == s.archive.report and disposition != InvalidReport,
        withinStoredLimit(s.archive, Progress),
        withinWindows(s.archive), not(hasNextFrame),
        s.observedBytes == decodedSize(s.archive), s.observedBytes <= progressLimit,
      }
      | ReviewRead(reference) => all {
        s.reader == Review, s.archive.regular, s.archive.encoding == Zstd, s.archive.end == CleanEof,
        s.archive.storedSize <= reviewLimit, decodedSize(s.archive) <= reviewLimit,
        withinWindows(s.archive), not(hasNextFrame),
        s.archive.report == Usable, s.archive.reviewConfigValid,
        reference == storedIdentity(s.archive),
      }
      | _ => true
    },
  }
}

module ReportArchive { import ReportArchiveModel(ACCEPT_VALID_PREFIX = false).* }
module ReportArchiveAcceptsValidPrefix { import ReportArchiveModel(ACCEPT_VALID_PREFIX = true).* }
