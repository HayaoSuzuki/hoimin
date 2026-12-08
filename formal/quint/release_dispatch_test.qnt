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
    .then(prepare(1, true, false)).expect(s.runs.nth(1).preparation == Admitted and Safety)

  run pendingDispatchCanMaterializeAfterRetryTest = init.then(publish(true))
    .then(dispatch(Unresolved, true)).then(dispatch(Accepted, true)).then(moveMain(2))
    .then(settle({ attempt: 1, tag: releaseTag, production: true }, true))
    .expect(s.runs.nth(0).request.attempt == 2 and s.runs.nth(0).checkout == 1
      and s.runs.nth(1).request.attempt == 1 and s.runs.nth(1).checkout == 2 and Safety)
    .then(settle({ attempt: 1, tag: releaseTag, production: true }, true).fail())

  run oldCheckoutSurvivesMainMoveTest = init.then(publish(true)).then(dispatch(Accepted, true))
    .then(moveMain(3)).then(dispatch(Accepted, true)).then(prepare(1, true, false))
    .expect(s.runs.nth(1).preparation == NotReachable and Safety)
    .then(moveMain(2)).then(prepare(1, true, false)).then(prepare(0, true, false))
    .expect(s.runs.nth(0).preparation == Admitted and s.runs.nth(1).preparation == NotReachable and Safety)

  run missingTagBlocksChildEvenWithDispatchReceiptTest = init.then(publish(true))
    .then(dispatch(Accepted, true)).then(prepare(0, false, false))
    .expect(s.runs.nth(0).preparation == UnresolvedRevision and s.lastResult == Acknowledged and Safety)

  run sameNameBranchCanResolveWhenTagIsMissingTest = init.then(publish(true))
    .then(dispatch(Accepted, true)).then(moveMain(2)).then(dispatch(Accepted, true))
    .then(prepare(0, false, true)).then(prepare(1, false, true))
    .expect(s.runs.nth(0).preparation == NotReachable and s.runs.nth(1).preparation == Admitted
      and s.runs.nth(1).resolved == 2 and Safety)
    .then(prepare(1, true, true)).expect(s.runs.nth(1).resolved == 1 and Safety)
}
