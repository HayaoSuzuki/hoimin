// The draft may change between requests. An observation authorizes one write;
// the REST service does not bind that observation atomically to the write.
module GitHubDraftWriteGuard {
  type Mutation = Delete | Upload | Publish
  type Observation = ExpectedDraft | OtherTag | OtherID | AlreadyPublished | Unavailable | Malformed
    | Prerelease | UnknownReleaseKind
  type Phase = Idle | NeedsRead | Ready | Halted | Finished
  type State = { plan: List[Mutation], written: List[Mutation], reads: List[Observation],
    phase: Phase, remote: Observation }

  var s: State
  action init = s' = { plan: [], written: [], reads: [], phase: Idle, remote: ExpectedDraft }

  action begin(plan: List[Mutation]): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: NeedsRead, plan: plan },
  }

  action changeRemote(value: Observation): bool = all {
    s.phase.in(Set(NeedsRead, Ready)),
    s' = { ...s, remote: value },
  }

  action observeWithPolicy(ignoreReleaseKind: bool): bool = all {
    s.phase == NeedsRead,
    val matches = s.remote == ExpectedDraft or
      (ignoreReleaseKind and s.remote.in(Set(Prerelease, UnknownReleaseKind)))
    s' = { ...s, reads: s.reads.append(s.remote),
      phase: if (matches) Ready else Halted },
  }

  action observe = observeWithPolicy(false)

  action write(reusePreviousRead: bool): bool = all {
    s.phase == Ready or (s.phase == NeedsRead and reusePreviousRead and s.written.length() > 0),
    val updated = s.written.append(s.plan[s.written.length()])
    s' = { ...s, written: updated,
      phase: if (updated.length() == s.plan.length()) Finished else NeedsRead },
  }

  action step = {
    nondet remote = Set(ExpectedDraft, OtherTag, OtherID, AlreadyPublished, Unavailable,
      Malformed, Prerelease, UnknownReleaseKind).oneOf()
    // Each asset can be kept, added, or replaced. Check interleavings across
    // two assets as well as between deletion and replacement of one asset.
    nondet first = Set([], [Upload], [Delete, Upload]).oneOf()
    nondet second = Set([], [Upload], [Delete, Upload]).oneOf()
    any {
      begin(first.concat(second).append(Publish)),
      changeRemote(remote), observe, write(false), s' = s,
    }
  }

  action changedAfterDeletion(reusePreviousRead: bool): bool = match s.phase {
    | Idle => begin([Delete, Upload, Publish])
    | NeedsRead =>
      if (s.written.length() == 0) observe
      else if (s.remote == ExpectedDraft) changeRemote(AlreadyPublished)
      else if (reusePreviousRead) write(true) else observe
    | Ready => write(reusePreviousRead)
    | _ => s' = s
  }

  action declinesUploadAfterPublicationStep = changedAfterDeletion(false)
  action reusesDraftObservationStep = changedAfterDeletion(true)

  val Safety = {
    val matchingReads = s.reads.indices().filter(index => s.reads[index] == ExpectedDraft)
    all {
      s.written.length() <= s.plan.length(),
      s.written.indices().forall(index => s.written[index] == s.plan[index] and index.in(matchingReads)),
    }
  }
}
