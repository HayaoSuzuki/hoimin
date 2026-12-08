module ReportArchiveInputTest {
  import ReportArchiveInputModel(FRAME_LIMIT = 3).* from "./report_archive_input"

  run suffixCannotAdmitPlainJsonlTest = init
    .then(selectInput(mislabeledPlain)).then(open).then(probe)
    .expect(s.format == Unselected and s.outcome == Rejected(UnsupportedFormat))

  run compressionWithoutSuffixTest = init
    .then(selectInput(external)).then(open).then(probe)
    .expect(s.format == CompressedJsonl)
    .then(nextFrame(Data)).then(finishArchive)
    .then(validateJsonl(true, false)).expect(s.outcome == Accepted)

  run imitatorWithInvalidContentTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(nextFrame(Data))
    .then(finishArchive).then(validateJsonl(false, false))
    .expect(s.archiveComplete and s.outcome == Rejected(InvalidJsonl))

  run validImitatorTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(nextFrame(Data))
    .then(finishArchive).then(validateJsonl(true, false)).expect(s.outcome == Accepted)

  run malformedLineCanFailBeforeArchiveEofTest = init
    .then(selectInput(external)).then(open).then(probe).then(nextFrame(Data))
    .then(replacePath).then(rejectJsonlBeforeEof)
    .expect(s.outcome == Rejected(InvalidJsonl) and not(s.archiveComplete) and
      s.checkedFile == external.id and s.path.id != external.id)

  run rejectsBrokenHeaderAfterDataTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Data)).then(nextFrame(BrokenHeader))
    .expect(s.framesSeen == 2 and not(s.archiveComplete) and s.outcome == Rejected(InvalidArchive))

  run nonRegularTest = init
    .then(selectInput(nonRegular)).then(open)
    .expect(s.outcome == Rejected(NonRegular) and s.format == Unselected)

  run formatProbeUsesOpenedFileTest = init
    .then(selectInput(imitator)).then(open).then(replacePath).then(probe)
    .expect(s.path.prefix == PlainBytes and s.format == CompressedJsonl)
    .then(nextFrame(Data)).then(finishArchive).then(validateJsonl(true, false))
    .expect(s.outcome == Accepted and s.checkedFile == imitator.id)

  run validationUsesOpenedFileTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(replacePath)
    .then(nextFrame(Data)).then(finishArchive).then(validateJsonl(true, false))
    .expect(s.outcome == Accepted and s.checkedFile == imitator.id)

  run boundaryIncludesEveryFrameKindTest = init
    .then(selectInput(leadingSkippable)).then(open).then(probe)
    .expect(s.format == CompressedJsonl)
    .then(nextFrame(Skippable)).then(nextFrame(Empty)).then(nextFrame(Data))
    .then(finishArchive).then(validateJsonl(true, false))
    .expect(s.framesSeen == 3 and s.outcome == Accepted)

  run emptyAndSkippableExhaustBudgetTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Empty)).then(nextFrame(Skippable)).then(nextFrame(Empty))
    .then(nextFrame(Data))
    .expect(s.outcome == Rejected(TooManyFrames) and s.sawData and not(s.hasDecodedBytes))

  run frameLimitTakesPrecedenceOverDictionaryTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Data)).then(nextFrame(Skippable)).then(nextFrame(Empty))
    .then(nextFrame(DictionaryRequired))
    .expect(s.outcome == Rejected(TooManyFrames) and s.framesSeen == 3)

  run dictionaryAfterDataTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Data)).then(nextFrame(DictionaryRequired))
    .expect(s.outcome == Rejected(UnsupportedDictionary) and s.framesSeen == 2)

  run emptyDataFrameIsRecognizedTest = init
    .then(selectInput(external)).then(open).then(probe).then(nextFrame(Empty))
    .expect(s.sawData and s.framesSeen == 1 and not(s.hasDecodedBytes))
    .then(finishArchive).expect(s.phase == Validating and s.archiveComplete)
    .then(validateJsonl(true, false)).expect(s.outcome == Rejected(InvalidJsonl))

  run noReportInMetadataTest = init
    .then(selectInput(leadingSkippable)).then(open).then(probe)
    .then(nextFrame(Skippable)).then(finishArchive)
    .expect(s.outcome == Rejected(NoDataFrame) and not(s.archiveComplete))

  run productionBoundaryTest = init.expect(all {
    hasFrameCredit(4095, productionFrameLimit),
    not(hasFrameCredit(4096, productionFrameLimit)),
  })
}
