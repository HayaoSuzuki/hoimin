// The release status, tag, and write are separate GitHub requests.
module GitHubDraftWriteGuard {
  type Mutation = Create | Delete | Upload | Publish
  type Observation = NoRelease | ExpectedDraft | OtherTag | OtherID | AlreadyPublished | Unavailable | Malformed
    | Prerelease | UnknownReleaseKind
  type TagCommit = BuildCommit | OtherCommit | MissingTag
  type Phase = Idle | NeedsRead | NeedsTag | Ready | AwaitingConfirmation | Halted | Finished
  type State = { plan: List[Mutation], written: List[Mutation], reads: List[Observation],
    phase: Phase, remote: Observation, remoteTag: TagCommit, tagReads: List[TagCommit],
    publishedTag: TagCommit, verifiedPublication: bool }

  var s: State
  action init = s' = { plan: [], written: [], reads: [], phase: Idle, remote: ExpectedDraft,
    remoteTag: BuildCommit, tagReads: [], publishedTag: MissingTag, verifiedPublication: false }

  action begin(plan: List[Mutation]): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: NeedsRead, plan: plan },
  }

  action beginMissing(plan: List[Mutation]): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: NeedsTag, plan: [Create].concat(plan), reads: [NoRelease] },
  }

  action beginPublished: bool = all {
    s.phase == Idle,
    s' = { ...s, phase: AwaitingConfirmation },
  }

  action changeRemote(value: Observation): bool = all {
    s.phase.in(Set(NeedsRead, NeedsTag, Ready)),
    s' = { ...s, remote: value },
  }

  action changeTag(value: TagCommit): bool = all {
    s.phase.in(Set(Idle, NeedsRead, NeedsTag, Ready, AwaitingConfirmation)),
    s' = { ...s, remoteTag: value },
  }

  action observeWithPolicy(ignoreReleaseKind: bool): bool = all {
    s.phase == NeedsRead,
    val matches = s.remote == ExpectedDraft or
      (ignoreReleaseKind and s.remote.in(Set(Prerelease, UnknownReleaseKind)))
    s' = { ...s, reads: s.reads.append(s.remote),
      phase: if (matches) NeedsTag else Halted },
  }

  action observe = observeWithPolicy(false)

  action observeTag(trustReleaseLabel: bool): bool = all {
    s.phase == NeedsTag,
    s' = { ...s, tagReads: s.tagReads.append(s.remoteTag),
      phase: if (trustReleaseLabel or s.remoteTag == BuildCommit) Ready else Halted },
  }

  action write(reusePreviousRead: bool): bool = all {
    s.phase == Ready or (s.phase == NeedsRead and reusePreviousRead and s.written.length() > 0),
    val updated = s.written.append(s.plan[s.written.length()])
    s' = { ...s, written: updated,
      phase: if (updated.length() == s.plan.length()) AwaitingConfirmation else NeedsRead },
  }

  action confirmPublication(verified: bool): bool = all {
    s.phase == AwaitingConfirmation,
    s' = { ...s, verifiedPublication: verified,
      publishedTag: if (verified) s.remoteTag else MissingTag,
      phase: if (verified and s.remoteTag == BuildCommit) Finished else Halted },
  }

  action step = any {
    {
      // Each asset can be kept, added, or replaced.
      nondet first = Set([], [Upload], [Delete, Upload]).oneOf()
      nondet second = Set([], [Upload], [Delete, Upload]).oneOf()
      val plan = first.concat(second).append(Publish)
      any { begin(plan), beginMissing(plan) }
    },
    beginPublished,
    {
      nondet remote = Set(ExpectedDraft, OtherTag, OtherID, AlreadyPublished, Unavailable,
        Malformed, Prerelease, UnknownReleaseKind).oneOf()
      changeRemote(remote)
    },
    {
      nondet tag = Set(BuildCommit, OtherCommit, MissingTag).oneOf()
      changeTag(tag)
    },
    observe,
    observeTag(false),
    write(false),
    {
      nondet verified = Bool.oneOf()
      confirmPublication(verified)
    },
    s' = s,
  }

  action changedAfterDeletion(reusePreviousRead: bool): bool = match s.phase {
    | Idle => begin([Delete, Upload, Publish])
    | NeedsRead =>
      if (s.written.length() == 0) observe
      else if (s.remote == ExpectedDraft) changeRemote(AlreadyPublished)
      else if (reusePreviousRead) write(true) else observe
    | NeedsTag => observeTag(false)
    | Ready => write(reusePreviousRead)
    | _ => s' = s
  }

  action declinesUploadAfterPublicationStep = changedAfterDeletion(false)
  action reusesDraftObservationStep = changedAfterDeletion(true)

  action gitTagMoved(trustReleaseLabel: bool): bool = match s.phase {
    | Idle => begin([Publish])
    | NeedsRead => observe
    | NeedsTag => if (s.remoteTag == BuildCommit) changeTag(OtherCommit) else observeTag(trustReleaseLabel)
    | Ready => write(false)
    | _ => s' = s
  }

  action declinesPublishAfterTagMoveStep = gitTagMoved(false)
  action trustsReleaseTagNameStep = gitTagMoved(true)

  val Safety = {
    all {
      s.written.length() <= s.plan.length(),
      s.written.indices().forall(index => {
        val expected = if (s.plan[index] == Create) NoRelease else ExpectedDraft
        s.written[index] == s.plan[index] and
          index.in(s.reads.indices().filter(i => s.reads[i] == expected)) and
          index.in(s.tagReads.indices().filter(i => s.tagReads[i] == BuildCommit))
      }),
      s.phase == Finished implies s.verifiedPublication and s.publishedTag == BuildCommit,
    }
  }
}
