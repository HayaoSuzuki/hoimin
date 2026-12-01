module ReportArchiveInputTest {
  import ReportArchiveInputModel(FRAME_LIMIT = 3).* from "./report_archive_input"

  run suffixCannotAdmitPlainJsonlTest = init
    .then(selectInput(mislabeledPlain)).then(open).then(probe)
    .expect(s.format == Unselected and s.outcome == Rejected(UnsupportedFormat))

  run compressionWithoutSuffixTest = init
    .then(selectInput(external)).then(open).then(probe)
    .expect(s.format == CompressedJsonl)
    .then(nextFrame(Data)).then(finish(true, false)).expect(s.outcome == Accepted)

  run imitatorWithInvalidContentTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(nextFrame(Data))
    .then(finish(false, false))
    .expect(s.format == CompressedJsonl and s.outcome == Rejected(InvalidArchive))

  run validImitatorTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(nextFrame(Data))
    .then(finish(true, false)).expect(s.outcome == Accepted)

  run closedOnDecoderErrorTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Data)).then(nextFrame(Broken))
    .expect(s.format == CompressedJsonl and s.outcome == Rejected(InvalidArchive))

  run nonRegularTest = init
    .then(selectInput(nonRegular)).then(open)
    .expect(s.outcome == Rejected(NonRegular) and s.format == Unselected)

  run formatProbeUsesOpenedFileTest = init
    .then(selectInput(imitator)).then(open).then(replacePath).then(probe)
    .expect(s.path.prefix == PlainBytes and s.format == CompressedJsonl)
    .then(nextFrame(Data)).then(finish(true, false))
    .expect(s.outcome == Accepted and s.checkedFile == imitator.id)

  run validationUsesOpenedFileTest = init
    .then(selectInput(imitator)).then(open).then(probe).then(replacePath)
    .then(nextFrame(Data)).then(finish(true, false))
    .expect(s.outcome == Accepted and s.checkedFile == imitator.id)

  run boundaryIncludesEveryFrameKindTest = init
    .then(selectInput(leadingSkippable)).then(open).then(probe)
    .expect(s.format == CompressedJsonl)
    .then(nextFrame(Skippable)).then(nextFrame(Empty)).then(nextFrame(Data))
    .then(finish(true, false)).expect(s.framesSeen == 3 and s.outcome == Accepted)

  run emptyAndSkippableExhaustBudgetTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Empty)).then(nextFrame(Skippable)).then(nextFrame(Empty))
    .then(nextFrame(Data))
    .expect(s.outcome == Rejected(TooManyFrames) and not(s.sawData))

  run dictionaryAfterDataTest = init
    .then(selectInput(external)).then(open).then(probe)
    .then(nextFrame(Data)).then(nextFrame(DictionaryRequired))
    .expect(s.outcome == Rejected(UnsupportedDictionary))

  run noReportInMetadataTest = init
    .then(selectInput(leadingSkippable)).then(open).then(probe)
    .then(nextFrame(Skippable)).then(nextFrame(Empty)).then(finish(true, false))
    .expect(s.outcome == Rejected(InvalidArchive))

  run productionBoundaryTest = init.expect(all {
    hasFrameCredit(4095, productionFrameLimit),
    not(hasFrameCredit(4096, productionFrameLimit)),
  })
}
