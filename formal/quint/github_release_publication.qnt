// One verified tag has a single publisher at a time. Asset workers can
// complete in any order. A failed command retains completed server writes.
module GitHubReleasePublication {
  type Release = Missing | Draft | Published
  type Phase = Idle | Creating | Uploading | LookingUpId | InspectingAssets | Publishing
    | ConfirmingPublication | LookingUpPublishedId | InspectingPublishedAssets | Succeeded | Failed
  type Asset = Absent | Previous | Starter | Verified | Changed
  type Reply = Rejected | AppliedWithoutReply | Acknowledged
  type Transfer = Unchanged | RemovedThenFailed | LeftStarter | StoredWithoutReply | Uploaded | UploadedChanged
  type State = { release: Release, phase: Phase, assets: int -> Asset, extraAsset: bool,
    localExtra: bool, uploadedExtra: bool, completed: Set[int], acknowledged: Set[int], attempts: int,
    publishedByJob: bool }

  var s: State
  pure val files = 1.to(3)
  pure val initial: State = { release: Missing, phase: Idle, assets: files.mapBy(_ => Absent),
    extraAsset: false, localExtra: false, uploadedExtra: false, completed: Set(),
    acknowledged: Set(), attempts: 0, publishedByJob: false }

  action init = s' = initial
  action initDraft = s' = { ...initial, release: Draft, extraAsset: true,
    assets: initial.assets.put(1, Previous).put(2, Starter) }

  action loadPublished(first: Asset): bool = all {
    s == initial,
    s' = { ...s, release: Published, assets: files.mapBy(_ => Verified).put(1, first) },
  }

  action inspectWith(trustPublished: bool): bool = all {
    s.phase.in(Set(Idle, Failed, Succeeded)) and s.attempts < 3,
    s' = { ...s, attempts: s.attempts + 1, localExtra: false, completed: Set(), acknowledged: Set(),
      phase: match s.release {
        | Missing => Creating
        | Draft => Uploading
        | Published => if (trustPublished) Succeeded else LookingUpPublishedId
      } },
  }

  action inspect = inspectWith(false)

  action addUnverifiedLocalAsset = all {
    s.phase == Uploading and not(s.localExtra),
    s' = { ...s, localExtra: true },
  }

  action create(reply: Reply): bool = all {
    s.phase == Creating,
    s' = match reply {
      | Rejected => { ...s, phase: Failed }
      | AppliedWithoutReply => { ...s, release: Draft, phase: Failed }
      | Acknowledged => { ...s, release: Draft, phase: Uploading }
    },
  }

  pure def contents(asset: Asset, outcome: Transfer): Asset = match outcome {
    | Unchanged => asset
    | RemovedThenFailed => Absent
    | LeftStarter => Starter
    | StoredWithoutReply => Verified
    | Uploaded => Verified
    | UploadedChanged => Changed
  }

  val remaining = files.exclude(s.completed)
  val complete = files.forall(name => s.assets.get(name) == Verified)

  action transfer(name: int, outcome: Transfer): bool = all {
    s.phase == Uploading and remaining.contains(name),
    s' = { ...s, assets: s.assets.put(name, contents(s.assets.get(name), outcome)),
      completed: s.completed.union(Set(name)),
      acknowledged: if (outcome.in(Set(Uploaded, UploadedChanged)))
        s.acknowledged.union(Set(name)) else s.acknowledged },
  }

  action finishUploadWith(useDirectory: bool): bool = all {
    s.phase == Uploading and remaining == Set(),
    val sentExtra = useDirectory and s.localExtra
    s' = { ...s, phase: if (s.acknowledged == files) LookingUpId else Failed,
      uploadedExtra: s.uploadedExtra or sentExtra, extraAsset: s.extraAsset or sentExtra },
  }

  action finishUpload = finishUploadWith(false)

  action lookupId(ok: bool): bool = all {
    s.phase.in(Set(LookingUpId, LookingUpPublishedId)),
    s' = { ...s, phase: if (not(ok)) Failed
      else if (s.phase == LookingUpId) InspectingAssets else InspectingPublishedAssets },
  }

  action checkDraftAssets(available: bool, bypass: bool): bool = all {
    s.phase == InspectingAssets,
    s' = { ...s, phase: if (available and (complete or bypass)) Publishing else Failed },
  }

  action publish(reply: Reply): bool = all {
    s.phase == Publishing,
    s' = match reply {
      | Rejected => { ...s, phase: ConfirmingPublication }
      | AppliedWithoutReply => { ...s, release: Published, phase: ConfirmingPublication, publishedByJob: true }
      | Acknowledged => { ...s, release: Published, phase: Succeeded, publishedByJob: true }
    },
  }

  action confirmPublication(visible: bool): bool = all {
    s.phase == ConfirmingPublication,
    s' = { ...s, phase: if (visible and s.release == Published) InspectingPublishedAssets else Failed },
  }

  action checkPublishedAssets(listingMatches: bool): bool = all {
    s.phase == InspectingPublishedAssets,
    s' = { ...s, phase: if (listingMatches and complete) Succeeded else Failed },
  }

  action step = {
    nondet name = files.oneOf()
    nondet outcome = Set(Unchanged, RemovedThenFailed, LeftStarter, StoredWithoutReply, Uploaded, UploadedChanged).oneOf()
    nondet reply = Set(Rejected, AppliedWithoutReply, Acknowledged).oneOf()
    nondet ok = Set(false, true).oneOf()
    any {
      if (ok) loadPublished(Verified) else loadPublished(Previous),
      inspect, create(reply), addUnverifiedLocalAsset, transfer(name, outcome), finishUpload, lookupId(ok),
      checkDraftAssets(ok, false), publish(reply), confirmPublication(ok), checkPublishedAssets(ok),
    }
  }

  action scenario(first: Transfer, createReply: Reply, patchReply: Reply): bool = match s.phase {
    | Creating => create(if (s.attempts == 1) createReply else Acknowledged)
    | Uploading =>
      if (remaining == Set()) finishUpload
      else {
        val name = s.completed.size() + 1
        transfer(name, if (s.attempts == 1 and name == 1) first else Uploaded)
      }
    | LookingUpId => lookupId(true)
    | LookingUpPublishedId => lookupId(true)
    | InspectingAssets => checkDraftAssets(true, false)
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
  action unverifiedLocalFileStep =
    if (s.phase == Uploading and not(s.localExtra)) addUnverifiedLocalAsset
    else scenario(Uploaded, Acknowledged, Acknowledged)

  action publishedMismatchStep =
    if (s.release == Missing) loadPublished(Previous) else starterThenRetryStep

  action trustsPublishedStateStep =
    if (s.release == Missing) loadPublished(Previous) else inspectWith(true)

  action uploadsDirectoryStep =
    if (s.phase == Uploading and s.localExtra and remaining == Set()) finishUploadWith(true)
    else unverifiedLocalFileStep

  action bypassesAssetCheckStep =
    if (s.phase == InspectingAssets) checkDraftAssets(true, true) else changedAssetThenRetryStep

  action trustsStoredAssetsStep =
    if (s.phase == Uploading and remaining == Set() and complete)
      s' = { ...s, phase: LookingUpId }
    else uploadLostReplyStep

  val Safety = all {
    not(s.uploadedExtra),
    (s.phase == Creating) implies s.release == Missing,
    s.phase.in(Set(Uploading, LookingUpId, InspectingAssets, Publishing)) implies s.release == Draft,
    s.phase.in(Set(LookingUpPublishedId, InspectingPublishedAssets, Succeeded)) implies s.release == Published,
    (s.phase == Succeeded or s.publishedByJob) implies complete,
    s.publishedByJob implies s.release == Published,
    s.acknowledged.subseteq(s.completed) and s.completed.subseteq(files),
    s.acknowledged.forall(name => s.assets.get(name).in(Set(Verified, Changed))),
    s.phase.in(Set(LookingUpId, InspectingAssets, Publishing)) implies s.acknowledged == files,
    (s.phase == Publishing) implies complete,
  }
}
