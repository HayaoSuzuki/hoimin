// One verified tag has a single publisher at a time. Asset workers can
// complete in any order. A failed command retains completed server writes.
module GitHubReleasePublication {
  type Release = Missing | Draft | Published
  type Phase = Idle | Creating | ConfirmingCreation | PlanningDraft | Uploading | InspectingAssets
    | CheckingDraftSnapshot | Publishing
    | ConfirmingPublication | InspectingPublishedAssets | Succeeded | Failed
  type Asset = Absent | Previous | Starter | Verified | Changed
  type Reply = Rejected | AppliedWithoutReply | Acknowledged
  type ReleaseKind = FullRelease | Prerelease | UnknownReleaseKind
  type AssetSnapshot = VerifiedSnapshot | ChangedSnapshot | IncompleteSnapshot | MalformedSnapshot | DuplicateIdsSnapshot
  type Transfer = Unchanged | RemovedThenFailed | LeftStarter | StoredWithoutReply | Uploaded | UploadedChanged
  type State = { release: Release, phase: Phase, assets: int -> Asset, extraAsset: bool,
    localExtra: bool, uploadedExtra: bool, selected: Set[int], kept: Set[int], completed: Set[int], attempts: int,
    initialReadAvailable: bool, matchedRelease: bool, publishedByJob: bool,
    confirmedIdentity: bool, verifiedPublishedSnapshot: bool, verifiedPublication: bool, verifiedDraftSnapshot: bool }

  var s: State
  pure val files = 1.to(3)
  pure val initial: State = { release: Missing, phase: Idle, assets: files.mapBy(_ => Absent),
    extraAsset: false, localExtra: false, uploadedExtra: false, selected: Set(),
    kept: Set(), completed: Set(), attempts: 0, initialReadAvailable: false,
    matchedRelease: false, publishedByJob: false, confirmedIdentity: false,
    verifiedPublishedSnapshot: false, verifiedPublication: false,
    verifiedDraftSnapshot: false }

  action init = s' = initial
  action initDraft = s' = { ...initial, release: Draft, extraAsset: true,
    assets: initial.assets.put(1, Previous).put(2, Starter) }

  action loadPartiallyVerifiedDraft = all {
    s == initial,
    s' = { ...s, release: Draft, assets: s.assets.put(1, Verified).put(2, Starter) },
  }

  action loadPublished(first: Asset): bool = all {
    s == initial,
    s' = { ...s, release: Published, assets: files.mapBy(_ => Verified).put(1, first) },
  }

  action inspectWith(available: bool, trustPublished: bool, assumeMissing: bool): bool = all {
    s.phase.in(Set(Idle, Failed, Succeeded)) and s.attempts < 3,
    s' = { ...s, attempts: s.attempts + 1, localExtra: false,
      selected: Set(), kept: Set(), completed: Set(),
      initialReadAvailable: available, matchedRelease: available and s.release != Missing,
      confirmedIdentity: false, verifiedPublishedSnapshot: false, verifiedPublication: false,
      verifiedDraftSnapshot: false,
      phase: if (not(available)) (if (assumeMissing) Creating else Failed)
      else match s.release {
        | Missing => Creating
        | Draft => PlanningDraft
        | Published => if (trustPublished) Succeeded else ConfirmingPublication
      } },
  }

  action inspect = inspectWith(true, false, false)
  action inspectUnavailable = inspectWith(false, false, false)

  action addUnverifiedLocalAsset = all {
    s.phase == Uploading and not(s.localExtra),
    s' = { ...s, localExtra: true },
  }

  action create(reply: Reply): bool = all {
    s.phase == Creating,
    s' = { ...s, phase: ConfirmingCreation, release: if (reply == Rejected) Missing else Draft },
  }

  action confirmCreation(available: bool): bool = all {
    s.phase == ConfirmingCreation,
    val matched = available and s.release == Draft
    s' = { ...s, matchedRelease: matched, phase: if (matched) PlanningDraft else Failed },
  }

  pure def contents(asset: Asset, outcome: Transfer): Asset = match outcome {
    | Unchanged => asset
    | RemovedThenFailed => Absent
    | LeftStarter => Starter
    | StoredWithoutReply => Verified
    | Uploaded => Verified
    | UploadedChanged => Changed
  }

  pure val distinctIds = [1, 2, 3]
  pure val repeatedIds = [1, 2, 1]
  pure val observedIds = Set(distinctIds, repeatedIds, [1, 0, 3])
  pure def validAssetIds(ids: List[int]): bool =
    ids.indices().map(i => ids.nth(i)).size() == ids.length() and
      ids.foldl(true, (valid, id) => valid and id > 0)

  pure val snapshots = Set(VerifiedSnapshot, ChangedSnapshot, IncompleteSnapshot, MalformedSnapshot, DuplicateIdsSnapshot)
  pure def matchesAssetSnapshot(snapshot: AssetSnapshot): bool =
    snapshot.in(Set(VerifiedSnapshot, DuplicateIdsSnapshot)) and
      validAssetIds(if (snapshot == DuplicateIdsSnapshot) repeatedIds else distinctIds)

  val remaining = s.selected.exclude(s.completed)
  val complete = files.forall(name => s.assets.get(name) == Verified)

  action transfer(name: int, outcome: Transfer): bool = all {
    s.phase == Uploading and remaining.contains(name),
    s' = { ...s, assets: s.assets.put(name, contents(s.assets.get(name), outcome)),
      completed: s.completed.union(Set(name)) },
  }

  action finishUploadWith(useDirectory: bool): bool = all {
    s.phase == Uploading and remaining == Set(),
    val sentExtra = useDirectory and s.localExtra
    s' = { ...s, phase: InspectingAssets,
      uploadedExtra: s.uploadedExtra or sentExtra, extraAsset: s.extraAsset or sentExtra },
  }

  action finishUpload = finishUploadWith(false)

  action planWithPolicy(available: bool, clobberVerified: bool): bool = all {
    s.phase == PlanningDraft,
    val kept = files.filter(name => s.assets.get(name) == Verified)
    val selected = if (clobberVerified) files else files.exclude(kept)
    s' = if (not(available)) { ...s, phase: Failed }
      else { ...s, selected: selected, kept: kept,
        phase: if (selected == Set()) CheckingDraftSnapshot else Uploading },
  }

  action plan(available: bool): bool = planWithPolicy(available, false)

  action checkDraftAssetsWithIds(available: bool, ids: List[int], bypass: bool): bool = all {
    s.phase == InspectingAssets,
    s' = { ...s, phase: if (available and validAssetIds(ids) and (complete or bypass))
      CheckingDraftSnapshot else Failed },
  }

  action checkDraftAssets(available: bool, bypass: bool): bool =
    checkDraftAssetsWithIds(available, distinctIds, bypass)

  // The release response can disagree with the earlier paginated inventory.
  action checkDraftSnapshot(snapshot: AssetSnapshot, ignoreSnapshot: bool): bool = all {
    s.phase == CheckingDraftSnapshot,
    val verified = matchesAssetSnapshot(snapshot)
    s' = { ...s, verifiedDraftSnapshot: verified,
      phase: if (verified or ignoreSnapshot) Publishing else Failed },
  }

  action publishWithPolicy(reply: Reply, trustAcknowledgement: bool): bool = all {
    s.phase == Publishing,
    val afterReply = if (reply == Acknowledged and trustAcknowledgement) Succeeded else ConfirmingPublication
    s' = if (reply == Rejected) { ...s, phase: ConfirmingPublication }
      else { ...s, release: Published, phase: afterReply, publishedByJob: true },
  }

  action publish(reply: Reply): bool = publishWithPolicy(reply, false)

  action confirmPublicationWithSnapshot(
    identityMatches: bool, kind: ReleaseKind, snapshot: AssetSnapshot,
    ignoreKind: bool, ignoreSnapshot: bool
  ): bool = all {
    s.phase == ConfirmingPublication,
    val published = identityMatches and s.release == Published
    val confirmed = published and kind == FullRelease
    val verifiedSnapshot = complete and matchesAssetSnapshot(snapshot)
    val confirmedRelease = (confirmed or (published and ignoreKind)) and (verifiedSnapshot or ignoreSnapshot)
    s' = { ...s, confirmedIdentity: confirmed, verifiedPublishedSnapshot: verifiedSnapshot,
      phase: if (confirmedRelease) InspectingPublishedAssets else Failed },
  }

  action confirmPublicationWithPolicy(identityMatches: bool, kind: ReleaseKind, ignoreKind: bool): bool =
    confirmPublicationWithSnapshot(identityMatches, kind, VerifiedSnapshot, ignoreKind, false)

  action confirmPublication(identityMatches: bool): bool =
    confirmPublicationWithPolicy(identityMatches, FullRelease, false)

  action checkPublishedAssetsWithIds(listingMatches: bool, ids: List[int], ignoreIds: bool): bool = all {
    s.phase == InspectingPublishedAssets,
    val matched = listingMatches and complete
    val verified = matched and validAssetIds(ids)
    s' = { ...s, phase: if (verified or (matched and ignoreIds)) Succeeded else Failed,
      verifiedPublication: verified },
  }

  action checkPublishedAssets(listingMatches: bool): bool =
    checkPublishedAssetsWithIds(listingMatches, distinctIds, false)

  action step = {
    nondet name = files.oneOf()
    nondet outcome = Set(Unchanged, RemovedThenFailed, LeftStarter, StoredWithoutReply, Uploaded, UploadedChanged).oneOf()
    nondet reply = Set(Rejected, AppliedWithoutReply, Acknowledged).oneOf()
    nondet ok = Set(false, true).oneOf()
    nondet kind = Set(FullRelease, Prerelease, UnknownReleaseKind).oneOf()
    any {
      if (ok) loadPublished(Verified) else loadPublished(Previous),
      loadPartiallyVerifiedDraft,
      inspectWith(ok, false, false), create(reply), confirmCreation(ok),
      addUnverifiedLocalAsset, transfer(name, outcome), finishUpload,
      plan(ok),
      {
        nondet ids = observedIds.oneOf()
        checkDraftAssetsWithIds(ok, ids, false)
      },
      {
        nondet snapshot = snapshots.oneOf()
        checkDraftSnapshot(snapshot, false)
      },
      publish(reply),
      {
        nondet snapshot = snapshots.oneOf()
        confirmPublicationWithSnapshot(ok, kind, snapshot, false, false)
      },
      {
        nondet ids = observedIds.oneOf()
        checkPublishedAssetsWithIds(ok, ids, false)
      },
    }
  }

  action scenario(first: Transfer, createReply: Reply, patchReply: Reply): bool = match s.phase {
    | Creating => create(if (s.attempts == 1) createReply else Acknowledged)
    | Uploading =>
      if (remaining == Set()) finishUpload
      else {
        val name = if (remaining.contains(1)) 1 else if (remaining.contains(2)) 2 else 3
        transfer(name, if (s.attempts == 1 and name == 1) first else Uploaded)
      }
    | ConfirmingCreation => confirmCreation(true)
    | PlanningDraft => plan(true)
    | InspectingAssets => checkDraftAssets(true, false)
    | CheckingDraftSnapshot => checkDraftSnapshot(VerifiedSnapshot, false)
    | Publishing => publish(if (s.attempts == 1) patchReply else Acknowledged)
    | ConfirmingPublication => confirmPublication(true)
    | InspectingPublishedAssets => checkPublishedAssets(true)
    | _ => inspect
  }

  action starterThenRetryStep = scenario(LeftStarter, Acknowledged, Acknowledged)
  action uploadLostReplyStep = scenario(StoredWithoutReply, Acknowledged, Acknowledged)
  action createLostReplyStep = scenario(Uploaded, AppliedWithoutReply, Acknowledged)
  action publishLostReplyStep = scenario(Uploaded, Acknowledged, AppliedWithoutReply)
  action changedAssetThenRetryStep = scenario(UploadedChanged, Acknowledged, Acknowledged)

  action acknowledgedWithUnverifiedListingStep = match s.phase {
    | InspectingPublishedAssets => checkPublishedAssets(false)
    | Failed => s' = s
    | _ => scenario(Uploaded, Acknowledged, Acknowledged)
  }
  action changedFinalDraftSnapshotStep = match s.phase {
    | CheckingDraftSnapshot => checkDraftSnapshot(ChangedSnapshot, false)
    | Failed => s' = s
    | _ => scenario(Uploaded, Acknowledged, Acknowledged)
  }
  action unverifiedLocalFileStep =
    if (s.phase == Uploading and not(s.localExtra)) addUnverifiedLocalAsset
    else scenario(Uploaded, Acknowledged, Acknowledged)

  action publishedMismatchStep =
    if (s.release == Missing) loadPublished(Previous) else starterThenRetryStep

  action retaggedOnRetryStep = match s.phase {
    | Idle => if (s.release == Missing) loadPublished(Verified) else inspect
    | ConfirmingPublication => confirmPublication(false)
    | _ => s' = s
  }

  action changedPublishedSnapshotWithPolicy(ignoreSnapshot: bool): bool = match s.phase {
    | Idle => if (s.release == Missing) loadPublished(Verified) else inspect
    | ConfirmingPublication => confirmPublicationWithSnapshot(true, FullRelease, ChangedSnapshot, false, ignoreSnapshot)
    | Failed => s' = s
    | _ => scenario(Uploaded, Acknowledged, Acknowledged)
  }

  action changedPublishedSnapshotStep = changedPublishedSnapshotWithPolicy(false)
  action ignoresPublishedSnapshotStep = changedPublishedSnapshotWithPolicy(true)

  action duplicateIdListingWithPolicy(ignoreIds: bool): bool = match s.phase {
    | Idle => if (s.release == Missing) loadPublished(Verified) else inspect
    | ConfirmingPublication => confirmPublication(true)
    | InspectingPublishedAssets => checkPublishedAssetsWithIds(true, repeatedIds, ignoreIds)
    | _ => s' = s
  }

  action duplicateIdListingStep = duplicateIdListingWithPolicy(false)
  action ignoresDuplicateIdListingStep = duplicateIdListingWithPolicy(true)

  action skipsExistingIdentityCheck = all {
    s.phase == ConfirmingPublication and s.release == Published and not(s.publishedByJob),
    s' = { ...s, phase: InspectingPublishedAssets, verifiedPublishedSnapshot: complete },
  }

  action trustsPublishedStateStep =
    if (s.release == Missing) loadPublished(Previous) else inspectWith(true, true, false)

  action uploadsDirectoryStep =
    if (s.phase == Uploading and s.localExtra and remaining == Set()) finishUploadWith(true)
    else unverifiedLocalFileStep

  action bypassesAssetCheckStep =
    if (s.phase == InspectingAssets) checkDraftAssets(true, true) else changedAssetThenRetryStep

  action repairsPartialDraftStep =
    if (s == initial) loadPartiallyVerifiedDraft else starterThenRetryStep

  action clobbersVerifiedAssetsStep =
    if (s.phase == PlanningDraft) planWithPolicy(true, true) else repairsPartialDraftStep

  action assumesMissingOnErrorStep = inspectWith(false, false, true)

  action bypassesCreateConfirmationStep = all {
    s.phase == ConfirmingCreation, s.release == Draft,
    s' = { ...s, phase: PlanningDraft },
  }

  val Safety = all {
    not(s.uploadedExtra),
    (s.phase == Creating) implies s.release == Missing and s.initialReadAvailable,
    s.phase.in(Set(Uploading, PlanningDraft, InspectingAssets, CheckingDraftSnapshot, Publishing)) implies
      s.release == Draft and s.matchedRelease,
    s.phase.in(Set(InspectingPublishedAssets, Succeeded)) implies
      s.release == Published and s.matchedRelease and s.confirmedIdentity and s.verifiedPublishedSnapshot,
    (s.phase == Succeeded or s.publishedByJob) implies complete,
    s.phase == Succeeded implies s.verifiedPublication,
    s.publishedByJob implies s.release == Published,
    s.completed.subseteq(s.selected) and s.selected.subseteq(files),
    s.kept.intersect(s.selected) == Set(),
    s.kept.forall(name => s.assets.get(name) == Verified),
    s.phase.in(Set(InspectingAssets, CheckingDraftSnapshot, Publishing)) implies s.completed == s.selected,
    s.phase.in(Set(CheckingDraftSnapshot, Publishing)) implies complete,
    s.phase == Publishing implies s.verifiedDraftSnapshot,
  }
}
