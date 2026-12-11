module ReleaseDispatchTest {
  import ReleaseDispatch.* from "./release_dispatch"

  run publishedWithoutReceiptBlocksDispatchTest = init.then(publish(false))
    .expect(s.requests == 0 and s.runs.length() == 0 and Safety)
    .then(dispatch(Accepted, true).fail())

  run confirmedPublicationEnablesDispatchTest = init.then(publish(false))
    .then(confirmOnRetry).then(dispatch(Accepted, true))
    .expect(s.runs.length() == 1 and Safety)

  run disabledDispatchDoesNotSendTest = init.then(publish(true))
    .expect(s.requests == 0 and s.runs.length() == 0 and Safety)
    .then(dispatch(Accepted, false).fail())

  run lostDispatchReceiptCreatesDistinctRunsForSameTagTest = init.then(publish(true))
    .then(dispatch(AcceptedWithoutReply, true))
    .expect(s.runs.length() == 1 and s.lastResult == Failed)
    .then(moveMain(2)).then(dispatch(Accepted, true))
    .expect(s.runs.length() == 2 and s.runs.nth(0).checkout == 1 and s.runs.nth(1).checkout == 2
      and s.lastResult == Acknowledged and Safety)
    .then(prepare(1)).expect(s.runs.nth(1).preparation == Admitted and Safety)

  run pendingDispatchCanMaterializeAfterRetryTest = init.then(publish(true))
    .then(dispatch(Unresolved, true)).then(dispatch(Accepted, true)).then(moveMain(2))
    .then(settle(requestFor(1), true))
    .expect(s.runs.nth(0).request.attempt == 2 and s.runs.nth(0).checkout == 1
      and s.runs.nth(1).request.attempt == 1 and s.runs.nth(1).checkout == 2 and Safety)
    .then(settle(requestFor(1), true).fail())

  run oldCheckoutSurvivesMainMoveTest = init.then(publish(true)).then(dispatch(Accepted, true))
    .then(moveMain(3)).then(dispatch(Accepted, true)).then(prepare(1))
    .expect(s.runs.nth(1).preparation == NotReachable and Safety)
    .then(moveMain(2)).then(prepare(1)).then(prepare(0))
    .expect(s.runs.nth(0).preparation == Admitted and s.runs.nth(1).preparation == NotReachable and Safety)

  run missingTagBlocksChildEvenWithDispatchReceiptTest = init.then(publish(true))
    .then(dispatch(Accepted, true)).then(moveTag(0)).then(prepare(0))
    .expect(s.runs.nth(0).preparation == UnresolvedRevision and s.lastResult == Acknowledged and Safety)

  action dispatchFromAdvancedMain = init.then(publish(true)).then(moveMain(2))
    .then(dispatch(Accepted, true)).then(moveTag(0))

  run missingTagWithSameNameBranchBlocksPreparationTest = dispatchFromAdvancedMain
    .then(sameNameBranchStep)
    .expect(s.runs.nth(0).preparation == UnresolvedRevision and Safety)
    .then(moveTag(buildCommit)).then(prepare(0)).expect(s.runs.nth(0).resolved == 1 and Safety)

  run resolvingSameNameBranchViolatesSafetyTest = dispatchFromAdvancedMain
    .then(resolvesSameNameBranchStep)
    .expect(s.runs.nth(0).preparation == Admitted and not(Safety))

  action lateDispatchSeesRetargetedRelease = init.then(publish(true)).then(dispatch(Unresolved, true))
    .then(moveMain(2)).then(moveTag(2)).then(settle(requestFor(1), true))

  run retargetedTagCannotReplaceProducerCommitTest = lateDispatchSeesRetargetedRelease
    .then(rejectsRetargetedTagStep)
    .expect(s.runs.nth(0).preparation == CommitMismatch and Safety)
    .then(moveTag(buildCommit)).then(prepare(0))
    .expect(s.runs.nth(0).preparation == Admitted and Safety)

  run omittingProducerCommitAllowsDifferentAncestorTest = lateDispatchSeesRetargetedRelease
    .then(omitsPublisherCommitStep)
    .expect(s.runs.nth(0).preparation == Admitted and not(Safety))

  run manualRecoveryCanSupplyOptionalCommitTest = init
    .expect(check(2, 2, 0) == Admitted and check(2, 2, 2) == Admitted and
      check(2, 2, 1) == CommitMismatch)
}
