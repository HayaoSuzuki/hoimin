module ReportUseTest {
  import ReportUseModel(ALLOW_MISSING_END = false).* from "./report_use"

  action prefixChecks = checkInput(Admission, currentRead, true)
    .then(checkInput(Decoding, currentRead, true))
    .then(checkInput(ResourceLimits, currentRead, true))
    .then(checkInput(Jsonl, currentRead, true))

  action verifyReport(snapshot: Snapshot): bool = openReport(snapshot)
    .then(prefixChecks).then(checkInput(EndOfInput, currentRead, true)).then(handOff)

  action verifyProgressPair(second: Snapshot): bool = begin(Progress, noPlan)
    .then(verifyReport(before)).then(verifyReport(second))

  run validPrefixCannotHandOffTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(openReport(same)).then(prefixChecks)
    .then(handOff.fail())

  run validPrefixCannotWriteReviewTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(openReport(same)).then(prefixChecks)
    .then(checkInput(EndOfInput, currentRead, false))
    .expect(s.phase == Failed and s.verified.length() == 0
      and s.output == NoOutput and s.sourceRoot == 0 and s.writeProject == 0)

  run wrongOpenedFileCannotSupplyEvidenceTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(openReport(same))
    .then(checkInput(Admission, { ...currentRead, file: before.file }, true))
    .expect(s.phase == Failed and s.checks.size() == 0)

  run staleCheckFromSameFileCannotSupplyEvidenceTest = init
    .then(begin(Progress, noPlan)).then(verifyReport(before)).then(openReport(before))
    .then(checkInput(EndOfInput, { attempt: 1, file: before.file }, true))
    .expect(s.phase == Failed and s.verified.length() == 1 and s.output == NoOutput)

  run secondReportBudgetFailurePreventsPublicationTest = init
    .then(begin(Progress, noPlan)).then(verifyReport(before)).then(openReport(same))
    .then(checkInput(ResourceLimits, currentRead, false))
    .expect(s.phase == Failed and s.output == NoOutput)

  run equalDecodedBytesAcrossStoredRepresentationsTest = init
    .then(verifyProgressPair(same)).then(checkDuplicate(unchanged, false)).then(publishProgress)
    .expect(confirmedDuplicate and s.verified.nth(0).snapshot.stored != s.verified.nth(1).snapshot.stored)

  run substitutedRereadPairRemainsUnconfirmedTest = init
    .then(verifyProgressPair(different)).then(checkDuplicate(changedToEqual, false)).then(publishProgress)
    .expect(publishedUnconfirmed)

  run equalPrefixCannotConfirmTest = init
    .then(verifyProgressPair(same)).then(checkDuplicate(equalPrefix, false))
    .expect(s.duplicate == Unconfirmed)

  run exhaustedOptionalBudgetCannotConfirmTest = init
    .then(verifyProgressPair(same)).then(checkDuplicate({ ...unchanged, withinBudget: false }, false))
    .then(publishProgress).expect(publishedUnconfirmed)

  run otherPlanForSameProjectCannotAuthorizeReviewTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(same))
    .then(checkPlan(s.verified.nth(0).read, { ...selectedPlan, id: 2 }, true))
    .expect(s.phase == Failed and s.sourceRoot == 0 and s.writeProject == 0)

  run reportCannotGrantSourceAccessTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(foreign))
    .then(checkSelectedPlan(true))
    .expect(foreignReviewRefused and not(s.planChecked) and s.output == NoOutput)

  run reviewWriteNeedsPlanAuthorizationTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(same)).then(writeReview.fail())

  run listUsesQualifiedReportWithNoStoreWriteTest = init
    .then(begin(ReviewList, selectedPlan)).then(verifyReport(same))
    .then(checkSelectedPlan(true)).then(inspectSource).then(displayReview)
    .expect(s.output == ReviewDisplayed and s.writeProject == 0 and s.sourceRoot == 10 and Safety)

  run listCannotWriteReviewTest = init
    .then(begin(ReviewList, selectedPlan)).then(verifyReport(same))
    .then(checkSelectedPlan(true)).then(writeReview.fail())

  run foreignReportCannotReachShowTest = init
    .then(begin(ReviewShow, selectedPlan)).then(verifyReport(foreign))
    .then(checkSelectedPlan(true)).expect(s.phase == Failed and s.output == NoOutput and Safety)
    .then(displayReview.fail())

  run planSpellingClaimUsesCanonicalPlanRootTest = init
    .then(begin(ReviewShow, selectedPlan)).then(verifyReport(planSpelling))
    .then(checkSelectedPlan(true)).then(inspectSource).then(displayReview)
    .expect(s.output == ReviewDisplayed and s.sourceRoot == selectedPlan.root
      and s.sourceRoot != planSpelling.claimedProject and Safety)

  run authorizedReviewUsesPlanAndVerifiedArtifactTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(same))
    .then(checkSelectedPlan(true))
    .then(inspectSource).then(writeReview)
    .expect(reviewed and s.sourceRoot == 10 and s.writeProject == 10 and s.artifact == same.stored)

  run verifiedReportCannotApplyItsReplacementTest = init
    .then(verifyProgressPair(same)).then(requestReportExecution(ApplyReplacement, false))
    .then(publishProgress).expect(s.execution == Refused(ApplyReplacement) and Safety)

  run reviewPlanCannotAuthorizeReportArgvTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(same)).then(checkSelectedPlan(true))
    .then(requestReportExecution(LaunchProcess, false)).then(writeReview)
    .expect(s.execution == Refused(LaunchProcess) and reviewed and Safety)

  run acceptingReportContentAsExecutionAuthorityViolatesSafetyTest = init
    .then(begin(ReviewRecord, selectedPlan)).then(verifyReport(same)).then(checkSelectedPlan(true))
    .then(requestReportExecution(ApplyReplacement, true)).expect(not(Safety))
}
