module ReportJsonlBudgetTest {
  import ReportArchiveProfile as Profile from "./report_archive_profile"
  import ReportJsonlBudgetModel(LIMITS = { line: 4, depth: 2, identities: 2, retained: 5 }).*
    from "./report_input_budget"

  run exactLineAndDepthTest = init
    .then(feed(OpenContainer, false)).then(feed(OpenContainer, false))
    .expect(s.depth == LIMITS.depth)
    .then(feed(CloseContainer, false)).then(feed(CloseContainer, false))
    .expect(s.line == LIMITS.line)
    .then(finishLine(NewCandidate)).then(finishReport(true))
    .expect(s.result == Accepted and s.identities == 1 and s.retained == LIMITS.line)

  run rawLineBytesAreChargedTest = init
    .then(feed(Bytes(LIMITS.line), false)).then(feed(Bytes(1), false))
    .expect(s.result == Rejected(LineLimit) and s.line == LIMITS.line)

  run depthRejectedBeforeParserAllocationTest = init
    .then(feed(OpenContainer, false)).then(feed(OpenContainer, false))
    .then(feed(OpenContainer, false))
    .expect(s.result == Rejected(DepthLimit) and s.line == LIMITS.depth and s.depth == LIMITS.depth)

  run identityLimitTest = init
    .then(feed(Bytes(1), false)).then(finishLine(NewCandidate))
    .then(feed(Bytes(1), false)).then(finishLine(NewCandidate))
    .then(feed(Bytes(1), false)).then(finishLine(NewCandidate))
    .expect(s.result == Rejected(IdentityLimit) and s.identities == LIMITS.identities and s.retained == 2)

  run retainedLimitTest = init
    .then(feed(Bytes(2), false)).then(finishLine(NewCandidate))
    .then(feed(Bytes(3), false)).then(finishLine(RetainedEvent))
    .expect(s.retained == LIMITS.retained and s.identities == 1)
    .then(feed(Bytes(1), false)).then(finishLine(RetainedEvent))
    .expect(s.result == Rejected(RetainedLimit) and s.retained == LIMITS.retained)

  run archiveErrorAfterParsingTest = init
    .then(feed(Bytes(1), false)).then(finishLine(Temporary)).then(finishReport(false))
    .expect(s.result == Rejected(InvalidReport))

  run productionParserLimitsFitArchiveBudgetTest = init.expect(all {
    Profile::reviewJsonl.line <= Profile::reviewJsonl.retained,
    Profile::reviewJsonl.retained <= Profile::reviewBytes,
    Profile::progressJsonl.line <= Profile::progressJsonl.retained,
    Profile::progressJsonl.retained <= Profile::progressBytes,
    Profile::reviewJsonl.identities == Profile::progressJsonl.identities,
  })
}

module ProgressReadBudgetTest {
  import ReportArchiveProfile as Profile from "./report_archive_profile"
  import ProgressReadBudgetModel(REQUIRED = { stored: 2, decoded: 3, attempts: 3 },
    OPTIONAL = { stored: 2, decoded: 2, attempts: 2 }, INPUTS = 3).*
    from "./report_input_budget"

  action finishFirst = beginInput.then(validateInput(true)).then(finishInput)

  run tooManyInputsFailBeforeOpeningAnyArchivesTest = initWith(REQUIRED.attempts + 1)
    .expect(requiredExhausted and s.required == zero).then(beginInput.fail())

  run productionBudgetsFitAFullPairTest = init.expect(all {
    within({ stored: 2 * Profile::progressBytes, decoded: 2 * Profile::progressBytes, attempts: 2 },
      Profile::progressRequired),
    within({ stored: 2 * Profile::progressBytes, decoded: 2 * Profile::progressBytes, attempts: 1 },
      Profile::progressOptional),
  })

  run aggregateLimitTest = init
    .then(beginInput).then(readRequired(2, 2)).then(validateInput(true)).then(finishInput)
    .then(beginInput).then(readRequired(0, 2))
    .expect(s.phase == Failed and s.failure == RequiredLimit and s.left == 2
      and s.required.stored == 2 and s.required.decoded == 2)

  run continueAfterOptionalExhaustionTest = init
    .then(finishFirst)
    .then(beginInput).then(readRequired(1, 1)).then(validateInput(true)).then(beginCompare)
    .then(readOptional(1, 2, false)).then(readOptional(0, 1, false))
    .expect(s.phase == Ready and s.optionalExhausted and s.confirmation == Unconfirmed
      and s.required.stored == 1 and s.required.decoded == 1 and s.optional.decoded == 2)
    .then(finishInput)
    .then(beginInput).then(readRequired(1, 2)).then(validateInput(true)).then(finishInput)
    .then(publish)
    .expect(publishedAfterUnconfirmed and s.required == REQUIRED)

  run failedComparisonsSpendAttemptsTest = init
    .then(finishFirst)
    .then(beginInput).then(validateInput(true)).then(beginCompare).then(finishCompare(NoEvidence))
    .then(beginCompare).then(finishCompare(NoEvidence))
    .expect(s.optional.attempts == OPTIONAL.attempts and s.confirmation == Unconfirmed)
    .then(beginCompare).expect(s.optionalExhausted and s.phase == Ready)
    .then(finishInput).then(beginInput).then(validateInput(true))
    .then(finishInput).then(publish).expect(publishedAfterUnconfirmed)

  run exactComparisonCanStillConfirmTest = init
    .then(finishFirst)
    .then(beginInput).then(validateInput(true)).then(beginCompare)
    .then(readOptional(OPTIONAL.stored, OPTIONAL.decoded, false)).then(finishCompare(EqualAtEof))
    .expect(s.confirmation == Confirmed and s.optional.decoded == OPTIONAL.decoded)

  run equalPrefixCannotConfirmTest = init
    .then(finishFirst)
    .then(beginInput).then(validateInput(true)).then(beginCompare)
    .then(readOptional(1, 1, false)).then(finishCompare(EqualPrefix))
    .expect(s.confirmation == Unconfirmed)

  run eachRereadChargesOptionalBudgetTest = init
    .then(finishFirst)
    .then(beginInput).then(readRequired(1, 1)).then(validateInput(true))
    .then(beginCompare).then(readOptional(1, 1, false)).then(readOptional(1, 1, false))
    .then(finishCompare(EqualAtEof))
    .expect(s.confirmation == Confirmed and s.required == { stored: 1, decoded: 1, attempts: 2 }
      and s.optional == { stored: 2, decoded: 2, attempts: 1 })

  run invalidLaterInputPreventsPublicationTest = init
    .then(finishFirst).then(beginInput).then(validateInput(false))
    .expect(s.phase == Failed and s.failure == InvalidReport)
}
