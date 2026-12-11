// A dispatch carries the producer commit. GitHub captures a checkout of main
// for the child run independently of the tag ref it will later resolve.
module ReleaseDispatch {
  type Publication = Draft | PublishedWithoutReceipt | Confirmed
  type Reply = Refused | Accepted | AcceptedWithoutReply | Unresolved
  type JobResult = NotRun | Failed | Acknowledged
  type Preparation = Unchecked | UnresolvedRevision | CommitMismatch | NotReachable | Admitted
  type Request = { attempt: int, tag: int, releaseCommit: int, manifestSha256: int, production: bool }
  type Run = { id: int, request: Request, checkout: int, preparation: Preparation,
    observedTag: int, resolved: int }
  type State = { publication: Publication, main: int, tagRevision: int, requests: int,
    waiting: Set[Request], runs: List[Run], lastResult: JobResult }

  var s: State

  pure val releaseTag = 1
  pure val buildCommit = 1
  pure val publishedManifestSha256 = 1
  pure val heads = Set(1, 2, 3)
  pure val tagRevisions = Set(0, buildCommit, 2)
  pure val initial: State = { publication: Draft, main: 1, tagRevision: buildCommit, requests: 0,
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

  action moveTag(revision: int): bool = all {
    tagRevisions.contains(revision) and revision != s.tagRevision,
    s' = { ...s, tagRevision: revision },
  }

  pure def requestFor(attempt: int): Request =
    { attempt: attempt, tag: releaseTag, releaseCommit: buildCommit,
      manifestSha256: publishedManifestSha256, production: true }

  pure def addRun(state: State, request: Request): State =
    { ...state, runs: state.runs.append({ id: state.runs.length() + 1,
      request: request, checkout: state.main, preparation: Unchecked, observedTag: 0, resolved: 0 }) }

  action submission(reply: Reply): bool = all {
    s.requests < 3,
    val request = requestFor(s.requests + 1)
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

  pure def check(commit: int, revision: int, expected: int): Preparation =
    if (commit == 0) UnresolvedRevision
    else if (expected != 0 and commit != expected) CommitMismatch
    else if (ancestor(commit, revision)) Admitted
    else NotReachable

  action prepareAt(index: int, commit: int, useLiveHead: bool, omitCommit: bool): bool = all {
    index.in(s.runs.indices()),
    tagRevisions.contains(commit),
    val child = s.runs.nth(index)
    val revision = if (useLiveHead) s.main else child.checkout
    val expected = if (omitCommit) 0 else child.request.releaseCommit
    s' = { ...s, runs: s.runs.replaceAt(index, { ...child,
      preparation: check(commit, revision, expected), observedTag: s.tagRevision, resolved: commit }) },
  }

  action prepare(index: int): bool = prepareAt(index, s.tagRevision, false, false)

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
      nondet revision = tagRevisions.oneOf()
      moveTag(revision)
    },
    {
      nondet reply = Set(Refused, Accepted, AcceptedWithoutReply, Unresolved).oneOf()
      dispatch(reply, true)
    },
    {
      nondet attempt = 1.to(3).oneOf()
      nondet accepted = Bool.oneOf()
      settle(requestFor(attempt), accepted)
    },
    {
      nondet index = 0.to(2).oneOf()
      prepare(index)
    },
  }

  action lostReceiptStep =
    if (s.publication == Draft) publish(false)
    else if (s.publication == PublishedWithoutReceipt) confirmOnRetry
    else if (s.requests == 0) dispatch(AcceptedWithoutReply, true)
    else if (s.requests == 1 and s.main == 1) moveMain(2)
    else if (s.requests == 1) dispatch(Accepted, true)
    else prepare(1)

  action lateDispatchStep =
    if (s.publication == Draft) publish(true)
    else if (s.requests == 0) dispatch(Unresolved, true)
    else if (s.requests == 1) dispatch(Accepted, true)
    else if (s.main == 1) moveMain(2)
    else if (s.waiting != Set()) settle(requestFor(1), true)
    else prepare(1)

  action pinnedCheckoutStep =
    if (s.publication == Draft) publish(true)
    else if (s.requests == 0) dispatch(Accepted, true)
    else if (s.main == 1) moveMain(3)
    else if (s.requests == 1) dispatch(Accepted, true)
    else if (s.runs.nth(1).preparation == Unchecked) prepare(1)
    else prepare(0)

  action checkoutWithoutTag(useSameNameBranch: bool): bool =
    if (s.publication == Draft) publish(true)
    else if (s.main == 1) moveMain(2)
    else if (s.requests == 0) dispatch(Accepted, true)
    else if (s.tagRevision != 0) moveTag(0)
    else if (useSameNameBranch) prepareAt(0, buildCommit, false, false)
    else prepare(0)

  action sameNameBranchStep = checkoutWithoutTag(false)
  action resolvesSameNameBranchStep = checkoutWithoutTag(true)

  action trustsPublishedStateStep =
    if (s.publication == PublishedWithoutReceipt) submission(Accepted)
    else lostReceiptStep

  action readsLiveCheckoutStep =
    if (s.requests == 2 and s.main == 3) prepareAt(0, s.tagRevision, true, false)
    else pinnedCheckoutStep

  action retargetedTag(omitCommit: bool): bool =
    if (s.publication == Draft) publish(true)
    else if (s.requests == 0) dispatch(Unresolved, true)
    else if (s.main == 1) moveMain(2)
    else if (s.tagRevision == buildCommit) moveTag(2)
    else if (s.waiting != Set()) settle(requestFor(1), true)
    else prepareAt(0, s.tagRevision, false, omitCommit)

  action rejectsRetargetedTagStep = retargetedTag(false)
  action omitsPublisherCommitStep = retargetedTag(true)

  val Safety = all {
    (s.requests > 0) implies s.publication == Confirmed,
    s.runs.length() + s.waiting.size() <= s.requests,
    s.waiting.forall(request =>
      request.releaseCommit == buildCommit and request.manifestSha256 == publishedManifestSha256),
    s.runs.indices().forall(index => s.runs.nth(index).id == index + 1),
    s.runs.indices().forall(index => {
      val child = s.runs.nth(index)
      child.request.tag == releaseTag and child.request.production and
        child.request.releaseCommit == buildCommit and child.resolved == child.observedTag and
        child.request.manifestSha256 == publishedManifestSha256 and
        not(s.waiting.contains(child.request)) and
        (child.preparation == Admitted implies child.resolved == child.request.releaseCommit) and
        ((child.preparation != Unchecked) implies
          child.preparation == check(child.resolved, child.checkout, child.request.releaseCommit))
    }),
    s.runs.indices().forall(i => s.runs.indices().forall(j =>
      (s.runs.nth(i).request == s.runs.nth(j).request) implies i == j)),
  }
}
