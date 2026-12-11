// An accepted dispatch captures a checkout of main and retains the original
// release tag. Job exit status and created workflow runs are separate records.
module ReleaseDispatch {
  type Publication = Draft | PublishedWithoutReceipt | Confirmed
  type Reply = Refused | Accepted | AcceptedWithoutReply | Unresolved
  type JobResult = NotRun | Failed | Acknowledged
  type Preparation = Unchecked | UnresolvedRevision | NotReachable | Admitted
  type Request = { attempt: int, tag: int, production: bool }
  type Run = { id: int, request: Request, checkout: int, preparation: Preparation, resolved: int }
  type State = { publication: Publication, main: int, requests: int,
    waiting: Set[Request], runs: List[Run], lastResult: JobResult }

  var s: State

  pure val releaseTag = 1
  pure val heads = Set(1, 2, 3)
  pure val initial: State = { publication: Draft, main: 1, requests: 0,
    waiting: Set(), runs: [], lastResult: NotRun }

  action init = s' = initial

  action publish(receipt: bool): bool = all {
    s.publication == Draft,
    s' = { ...s, publication: if (receipt) Confirmed else PublishedWithoutReceipt },
  }

  action confirmOnRetry = all {
    s.publication == PublishedWithoutReceipt,
    s' = { ...s, publication: Confirmed },
  }

  action moveMain(revision: int): bool = all {
    heads.contains(revision) and revision != s.main,
    s' = { ...s, main: revision },
  }

  pure def addRun(state: State, request: Request): State =
    { ...state, runs: state.runs.append({ id: state.runs.length() + 1,
      request: request, checkout: state.main, preparation: Unchecked, resolved: 0 }) }

  action submission(reply: Reply): bool = all {
    s.requests < 3,
    val request = { attempt: s.requests + 1, tag: releaseTag, production: true }
    val submitted = { ...s, requests: request.attempt,
      lastResult: if (reply == Accepted) Acknowledged else Failed }
    s' = match reply {
      | Refused => submitted
      | Accepted => addRun(submitted, request)
      | AcceptedWithoutReply => addRun(submitted, request)
      | Unresolved => { ...submitted, waiting: s.waiting.union(Set(request)) }
    },
  }

  action dispatch(reply: Reply, autoPublish: bool): bool = all {
    s.publication == Confirmed and autoPublish,
    submission(reply),
  }

  action settle(request: Request, accepted: bool): bool = all {
    s.waiting.contains(request),
    val settled = { ...s, waiting: s.waiting.exclude(Set(request)) }
    s' = if (accepted) addRun(settled, request) else settled,
  }

  pure def ancestor(commit: int, revision: int): bool =
    (commit == 1 and revision.in(Set(1, 2))) or (commit == 2 and revision == 2)

  pure def check(commit: int, revision: int): Preparation =
    if (commit == 0) UnresolvedRevision
    else if (ancestor(commit, revision)) Admitted
    else NotReachable

  action prepareAt(index: int, commit: int, useLiveHead: bool): bool = all {
    index.in(s.runs.indices()),
    commit.in(Set(0, 1, 2)),
    val child = s.runs.nth(index)
    val revision = if (useLiveHead) s.main else child.checkout
    s' = { ...s, runs: s.runs.replaceAt(index, { ...child,
      preparation: check(commit, revision), resolved: commit }) },
  }

  action prepare(index: int, tagPresent: bool): bool =
    prepareAt(index, if (tagPresent) releaseTag else 0, false)

  action step = any {
    {
      nondet receipt = Bool.oneOf()
      publish(receipt)
    },
    confirmOnRetry,
    {
      nondet revision = heads.oneOf()
      moveMain(revision)
    },
    {
      nondet reply = Set(Refused, Accepted, AcceptedWithoutReply, Unresolved).oneOf()
      dispatch(reply, true)
    },
    {
      nondet attempt = 1.to(3).oneOf()
      nondet accepted = Bool.oneOf()
      settle({ attempt: attempt, tag: releaseTag, production: true }, accepted)
    },
    {
      nondet index = 0.to(2).oneOf()
      nondet tagPresent = Bool.oneOf()
      prepare(index, tagPresent)
    },
  }

  action lostReceiptStep =
    if (s.publication == Draft) publish(false)
    else if (s.publication == PublishedWithoutReceipt) confirmOnRetry
    else if (s.requests == 0) dispatch(AcceptedWithoutReply, true)
    else if (s.requests == 1 and s.main == 1) moveMain(2)
    else if (s.requests == 1) dispatch(Accepted, true)
    else prepare(1, true)

  action lateDispatchStep =
    if (s.publication == Draft) publish(true)
    else if (s.requests == 0) dispatch(Unresolved, true)
    else if (s.requests == 1) dispatch(Accepted, true)
    else if (s.main == 1) moveMain(2)
    else if (s.waiting != Set()) settle({ attempt: 1, tag: releaseTag, production: true }, true)
    else prepare(1, true)

  action pinnedCheckoutStep =
    if (s.publication == Draft) publish(true)
    else if (s.requests == 0) dispatch(Accepted, true)
    else if (s.main == 1) moveMain(3)
    else if (s.requests == 1) dispatch(Accepted, true)
    else if (s.runs.nth(1).preparation == Unchecked) prepare(1, true)
    else prepare(0, true)

  action checkoutWithoutTag(useSameNameBranch: bool): bool =
    if (s.publication == Draft) publish(true)
    else if (s.main == 1) moveMain(2)
    else if (s.requests == 0) dispatch(Accepted, true)
    else if (useSameNameBranch) prepareAt(0, 2, false)
    else prepare(0, false)

  action sameNameBranchStep = checkoutWithoutTag(false)
  action resolvesSameNameBranchStep = checkoutWithoutTag(true)

  action trustsPublishedStateStep =
    if (s.publication == PublishedWithoutReceipt) submission(Accepted)
    else lostReceiptStep

  action readsLiveCheckoutStep =
    if (s.requests == 2 and s.main == 3) prepareAt(0, 1, true)
    else pinnedCheckoutStep

  val Safety = all {
    (s.requests > 0) implies s.publication == Confirmed,
    s.runs.length() + s.waiting.size() <= s.requests,
    s.runs.indices().forall(index => s.runs.nth(index).id == index + 1),
    s.runs.indices().forall(index => {
      val child = s.runs.nth(index)
      child.request.tag == releaseTag and child.request.production and
        child.resolved.in(Set(0, releaseTag)) and
        not(s.waiting.contains(child.request)) and
        ((child.preparation != Unchecked) implies child.preparation == check(child.resolved, child.checkout))
    }),
    s.runs.indices().forall(i => s.runs.indices().forall(j =>
      (s.runs.nth(i).request == s.runs.nth(j).request) implies i == j)),
  }
}
