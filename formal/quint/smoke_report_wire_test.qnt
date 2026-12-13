module SmokeReportWireTest {
  import SmokeReportWire.* from "./smoke_report_wire"

  run acceptsEqualCRLFTest = init.then(capture(crlf, false)).then(decode(Complete(crlf), true))
    .then(verify).expect(s.phase == Accepted and Safety)

  run rejectsEqualJSONWithDifferentBytesTest = init.then(capture(crlf, false)).then(decode(Complete(lf), true))
    .then(verify).expect(s.phase == Rejected and Safety)

  run identicalBareCRIsPreservedTest = init.then(capture(cr, false)).then(decode(Complete(cr), true))
    .then(verify).expect(s.phase == Accepted and Safety)

  run normalizedStdoutCanAcceptDifferentBytesTest = init.then(capture(crlf, true)).then(decode(Complete(lf), true))
    .then(verify).expect(s.phase == Accepted and not(Safety))

  run normalizedStdoutCanRejectIdenticalBytesTest = init.then(capture(crlf, true)).then(decode(Complete(crlf), true))
    .then(verify).expect(s.phase == Rejected and not(Safety))

  run equalBytesDoNotExcuseIncompleteRunTest = init.then(capture(lf, false)).then(decode(Complete(lf), false))
    .then(verify).expect(s.phase == Rejected and Safety)

  run trailingFrameIsNotASuccessfulDecodeTest = init.then(capture(lf, false)).then(decode(Trailing, true))
    .then(verify).expect(s.phase == Rejected and Safety)

  run unicodeInStringTest = {
    val wire = unicodeInString(LineSeparator, [CR, LF])
    init.then(capture(wire, false)).then(decode(Complete(wire), true))
      .then(verify).expect(s.phase == Accepted and Safety)
  }

  run unicodeBetweenObjectsTest = {
    val wire = unicodeBetweenObjects(Nel)
    init.then(capture(wire, false)).then(decode(Complete(wire), true))
      .then(verify).expect(s.phase == Rejected and Safety)
  }

  run unicodeLineSplittingRejectsValidStringTest = {
    val wire = unicodeInString(ParagraphSeparator, [LF])
    init.then(capture(wire, false)).then(decode(Complete(wire), true))
      .then(verifyWithLinePolicy(true)).expect(s.phase == Rejected and not(Safety))
  }

  run unicodeLineSplittingAcceptsInvalidBoundaryTest = {
    val wire = unicodeBetweenObjects(LineSeparator)
    init.then(capture(wire, false)).then(decode(Complete(wire), true))
      .then(verifyWithLinePolicy(true)).expect(s.phase == Accepted and not(Safety))
  }

  run falseIsNotSuccessfulSummaryTest =
    init.then(booleanSummaryExitStep).then(booleanSummaryExitStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run mutantExitAboveI32Test =
    init.then(mutantExitAboveI32Step).then(mutantExitAboveI32Step)
      .then(verify).expect(s.phase == Rejected and Safety)

  run coercionAcceptsFalseSummaryTest =
    init.then(booleanSummaryExitStep).then(booleanSummaryExitStep)
      .then(verifyWithPolicy({ ...strictPolicy, uncheckedExits: true })).expect(s.phase == Accepted and not(Safety))

  run uncheckedMutantExitAcceptsAboveI32Test =
    init.then(mutantExitAboveI32Step).then(mutantExitAboveI32Step)
      .then(verifyWithPolicy({ ...strictPolicy, uncheckedExits: true })).expect(s.phase == Accepted and not(Safety))

  run asciiBlankRecordIsAllowedTest =
    init.then(asciiBlankReportStep).then(asciiBlankReportStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run equalityStillIncludesBlankRecordBytesTest =
    init.then(capture(asciiBlankReport, false)).then(decode(Complete(crlf), true))
      .then(verify).expect(s.phase == Rejected and Safety)

  run nonJsonBlankRecordIsRejectedTest =
    init.then(unicodeBlankReportStep).then(unicodeBlankReportStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run generalWhitespaceFilteringSkipsInvalidRecordTest =
    init.then(skipsInvalidBlankRecordStep).then(skipsInvalidBlankRecordStep)
      .then(skipsInvalidBlankRecordStep).expect(s.phase == Accepted and not(Safety))

  run bareConstantInIgnoredConfigurationIsRejectedTest =
    init.then(bareConstantReportStep).then(bareConstantReportStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run quotedConstantsRemainStringsTest =
    init.then(quotedConstantsReportStep).then(quotedConstantsReportStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run validExponentGrammarIsAcceptedTest = {
    val wire = configValueWire([LargeExponent, NegativeLargeExponent])
    init.then(capture(wire, false)).then(decode(Complete(wire), true))
      .then(verify).expect(s.phase == Accepted and Safety)
  }

  run treatingBareConstantsAsNumbersViolatesSafetyTest =
    init.then(acceptsBareConstantStep).then(acceptsBareConstantStep)
      .then(acceptsBareConstantStep).expect(s.phase == Accepted and not(Safety))

  run duplicateCheckedFieldsAreRejectedTest =
    init.then(duplicateSummaryStep).then(duplicateSummaryStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run duplicateOpaqueFieldsAreAllowedTest =
    init.then(opaqueDuplicateStep).then(opaqueDuplicateStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run keepingTheLastDuplicateViolatesSafetyTest =
    init.then(acceptsLastDuplicateStep).then(acceptsLastDuplicateStep)
      .then(acceptsLastDuplicateStep).expect(s.phase == Accepted and not(Safety))

  run singleOutcomeVariantIsAllowedTest =
    init.then(singleOutcomeStep).then(singleOutcomeStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run mixedOutcomesAreRejectedTest =
    init.then(mixedOutcomeStep).then(mixedOutcomeStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run mixedTerminationsAreRejectedTest =
    init.then(mixedTerminationStep).then(mixedTerminationStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run partialVariantMatchingViolatesSafetyTest =
    init.then(acceptsPartialVariantStep).then(acceptsPartialVariantStep)
      .then(acceptsPartialVariantStep).expect(s.phase == Accepted and not(Safety))

  run missingExecutionOutputRejectsReportTest =
    init.then(missingOutputStep).then(missingOutputStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run maximumOutputAndElapsedEvidenceIsAcceptedTest =
    init.then(maximumEvidenceStep).then(maximumEvidenceStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run ignoringExecutionEvidenceViolatesSafetyTest =
    init.then(acceptsUncheckedEvidenceStep).then(acceptsUncheckedEvidenceStep)
      .then(acceptsUncheckedEvidenceStep).expect(s.phase == Accepted and not(Safety))

  run wrongMutantStatusRejectsReportTest =
    init.then(wrongStatusStep).then(wrongStatusStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run wrongSummaryScoreRejectsReportTest =
    init.then(wrongScoreStep).then(wrongScoreStep)
      .then(verify).expect(s.phase == Rejected and Safety)

  run exactFractionalScoreIsAcceptedTest =
    init.then(fractionalResultStep).then(fractionalResultStep)
      .then(verify).expect(s.phase == Accepted and Safety)

  run ignoringResultConsistencyViolatesSafetyTest =
    init.then(acceptsUncheckedResultStep).then(acceptsUncheckedResultStep)
      .then(acceptsUncheckedResultStep).expect(s.phase == Accepted and not(Safety))

  run increasingSequencesMayHaveGapsTest =
    init.then(equalReportStep(sequenceGapReport)).then(equalReportStep(sequenceGapReport))
      .then(verify).expect(s.phase == Accepted and Safety)

  run finishingWithoutStartingIsRejectedTest =
    init.then(equalReportStep(missingStartReport)).then(equalReportStep(missingStartReport))
      .then(verify).expect(s.phase == Rejected and Safety)

  run ignoringEventLifecycleViolatesSafetyTest =
    init.then(acceptsUncheckedLifecycleStep).then(acceptsUncheckedLifecycleStep)
      .then(acceptsUncheckedLifecycleStep).expect(s.phase == Accepted and not(Safety))

  run differentKnownResourceModesAreAcceptedTest = {
    val wire = wireWithProcessEvidence({ ...ordinaryProcessEvidence, mutantModes: [BestEffortMode, HardMode] })
    init.then(equalReportStep(wire)).then(equalReportStep(wire))
      .then(verify).expect(s.phase == Accepted and Safety)
  }

  run missingBaselineOutputIsRejectedTest =
    init.then(equalReportStep(missingBaselineOutputReport)).then(equalReportStep(missingBaselineOutputReport))
      .then(verify).expect(s.phase == Rejected and Safety)

  run ignoringProcessEvidenceViolatesSafetyTest =
    init.then(acceptsUncheckedProcessEvidenceStep).then(acceptsUncheckedProcessEvidenceStep)
      .then(acceptsUncheckedProcessEvidenceStep).expect(s.phase == Accepted and not(Safety))
}
