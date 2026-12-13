module ReportArchiveTest {
  import ReportArchiveModel(ACCEPT_VALID_PREFIX = false).* from "./report_archive"

  action decodeNext = admitFrame(false).then(decodeFrame)

  run plainInputRejectedTest = {
    nondet reader = Set(Progress, Review).oneOf()
    init.then(openExisting(plain)).then(beginRead(reader))
      .expect(s.result == Rejected(UnsupportedEncoding) and s.observedBytes == 0)
  }

  run savedExportTest = init
    .then(startExport(Usable))
    .expect(s.exportStatus == ExportPending and s.archive.end == TruncatedFrame)
    .then(finishExport(true))
    .expect(s.exportStatus == ExportSaved and s.archive.jsonl == plain.jsonl)
    .then(beginRead(Review))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == ReviewRead(storedIdentity(compressed)))

  run interruptedExportTest = init
    .then(startExport(Usable))
    .then(finishExport(false))
    .then(beginRead(Progress))
    .expect(s.result == Pending and s.archive.report == Usable)
    .then(decodeNext)
    .then(finishRead)
    .expect(s.exportStatus == ExportFailed and s.result == Rejected(BadEnd))

  run invalidDecodedReportTest = init
    .then(openExisting(invalid))
    .then(beginRead(Progress))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == Rejected(BadReport))

  run configValidationTest = {
    nondet reader = Set(Progress, Review).oneOf()
    init
      .then(openExisting(projectedReport))
      .then(beginRead(reader))
      .then(decodeNext)
      .then(finishRead)
      .expect(s.result == (if (reader == Progress) ProgressRead(Usable) else Rejected(BadReport)))
  }

  run nonRegularInputTest = init
    .then(openExisting({ ...compressed, regular: false }))
    .then(beginRead(Progress))
    .expect(s.result == Rejected(NonRegular))

  run incompleteProgressTest = init
    .then(openExisting(unusable))
    .then(beginRead(Progress))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == ProgressRead(Unusable))

  run incompleteReviewTest = init
    .then(openExisting(unusable))
    .then(beginRead(Review))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == Rejected(ReviewUnusable))

  run reviewExactLimitTest = init
    .then(openExisting(reviewStoredBoundary))
    .then(beginRead(Review))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == ReviewRead(storedIdentity(reviewStoredBoundary)))

  run reviewStoredLimitTest = init
    .then(openExisting(storedOverLimit))
    .then(beginRead(Review))
    .expect(s.result == Rejected(StoredLimit))

  run reviewDecodedLimitTest = init
    .then(openExisting(expansionOverLimit))
    .then(beginRead(Review))
    .then(decodeNext)
    .expect(s.result == Rejected(DecodedLimit) and s.observedBytes == reviewLimit + 1)

  run progressBeyondReviewLimitTest = init
    .then(openExisting(expansionOverLimit))
    .then(beginRead(Progress))
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == ProgressRead(Usable))

  run rejectionAfterValidPrefixTest = {
    nondet badEnd = Set(CorruptFrame, TrailingGarbage, ChangedFile).oneOf()
    nondet reader = Set(Progress, Review).oneOf()
    init
      .then(openExisting({ ...compressed, end: badEnd }))
      .then(beginRead(reader))
      .then(decodeNext)
      .then(finishRead)
      .expect(s.result == Rejected(BadEnd))
  }

  run exactByteIdentityTest = {
    val reencoded = { ...compressed, encodingVariant: 1 }
    val whitespaceChanged = { ...compressed, jsonl: 7 }
    init.expect(all {
      not(progressIdentical(plain, compressed)),
      progressIdentical(compressed, reencoded),
      storedIdentity(compressed) != storedIdentity(reencoded),
      not(progressIdentical(compressed, whitespaceChanged)),
      not(progressIdentical(compressed, { ...compressed, end: ChangedFile })),
    })
  }

  run progressExactLimitTest = init
    .then(openExisting(progressStoredBoundary))
    .then(beginRead(Progress))
    .then(decodeNext)
    .expect(s.observedBytes == progressLimit)
    .then(finishRead)
    .expect(s.result == ProgressRead(Usable))

  run progressStoredLimitTest = init
    .then(openExisting(progressStoredOver))
    .then(beginRead(Progress))
    .expect(s.result == Rejected(StoredLimit) and s.observedBytes == 0)

  run progressCumulativeLimitTest = init
    .then(openExisting(twoFrameExpansion))
    .then(beginRead(Progress))
    .then(decodeNext)
    .expect(s.observedBytes == progressLimit - 1 and s.nextFrame == 1)
    .then(decodeNext)
    .expect(s.result == Rejected(DecodedLimit) and s.observedBytes == progressLimit + 1
      and s.nextFrame == 1)

  run validConcatenatedFramesTest = init
    .then(openExisting(twoFrames))
    .then(beginRead(Review))
    .then(decodeNext)
    .expect(s.result == Pending)
    .then(decodeNext)
    .then(finishRead)
    .expect(s.result == ReviewRead(storedIdentity(twoFrames)) and s.nextFrame == 2)

  run oversizedFirstWindowTest = {
    nondet reader = Set(Progress, Review).oneOf()
    init
      .then(openExisting(largeWindow))
      .then(beginRead(reader))
      .then(admitFrame(false))
      .expect(s.result == Rejected(WindowLimit) and s.observedBytes == 0)
  }

  run oversizedLaterWindowTest = init
    .then(openExisting(laterLargeWindow))
    .then(beginRead(Progress))
    .then(decodeNext)
    .then(admitFrame(false))
    .expect(s.result == Rejected(WindowLimit) and s.observedBytes == smallFrame.outputBytes)

  run allWindowDescriptorsHaveTheExpectedCutoffTest = init.expect(all {
    0.to(255).forall(descriptor =>
      (descriptorWindowForAdmission(descriptor) <= windowLimit) == (descriptor <= 104)),
    descriptorWindowForAdmission(104) == windowLimit,
    descriptorWindowForAdmission(105) == windowLimit + windowLimit / 8,
  })

  run encodedWindowAtTheLimitDecodesTest = init
    .then(openExisting(descriptorAtLimit)).then(beginRead(Progress))
    .then(decodeNext).then(decodeNext).then(finishRead)
    .expect(s.result == ProgressRead(Usable) and s.nextFrame == 2 and Safety)

  run encodedWindowPastTheLimitKeepsOnlyTheDecodedPrefixTest = init
    .then(openExisting(descriptorPastLimit)).then(beginRead(Progress))
    .then(decodeNext).then(admitFrame(false))
    .expect(s.result == Rejected(WindowLimit) and s.observedBytes == smallFrame.outputBytes
      and s.nextFrame == 1 and Safety)

  run duplicateBudgetTest = init.expect(all {
    not(progressIdentical(compressed, progressStoredOver)),
    not(progressIdentical(compressed, largeWindow)),
    not(progressIdentical(twoFrameExpansion, twoFrameExpansion)),
  })
}
