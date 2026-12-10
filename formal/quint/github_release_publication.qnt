// One verified tag has a single publisher at a time. Asset workers can
// complete in any order. A failed command retains completed server writes.
module GitHubReleasePublication {
  type Release = Missing | Draft | Published
  type Phase = Idle | Creating | Uploading | LookingUpId | InspectingAssets | Publishing | Succeeded | Failed
  type Asset = Absent | Previous | Starter | Verified | Changed
  type Reply = Rejected | AppliedWithoutReply | Acknowledged
  type Transfer = Unchanged | RemovedThenFailed | LeftStarter | StoredWithoutReply | Uploaded | UploadedChanged
  type State = { release: Release, phase: Phase, assets: int -> Asset, extraAsset: bool,
    localExtra: bool, uploadedExtra: bool, completed: Set[int], acknowledged: Set[int], attempts: int }

  var s: State
  pure val files = 1.to(3)
  pure val initial: State = { release: Missing, phase: Idle, assets: files.mapBy(_ => Absent),
    extraAsset: false, localExtra: false, uploadedExtra: false, completed: Set(), acknowledged: Set(), attempts: 0 }

  action init = s' = initial
  action initDraft = s' = { ...initial, release: Draft, extraAsset: true,
    assets: initial.assets.put(1, Previous).put(2, Starter) }

  action inspect = all {
    s.phase.in(Set(Idle, Failed, Succeeded)) and s.attempts < 3,
    s' = { ...s, attempts: s.attempts + 1, localExtra: false, completed: Set(), acknowledged: Set(),
      phase: match s.release { | Missing => Creating | Draft => Uploading | Published => Succeeded } },
  }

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
    s.phase == LookingUpId,
    s' = { ...s, phase: if (ok) InspectingAssets else Failed },
  }

  action checkDraftAssets(available: bool, bypass: bool): bool = all {
    s.phase == InspectingAssets,
    s' = { ...s, phase: if (available and (complete or bypass)) Publishing else Failed },
  }

  action publish(reply: Reply): bool = all {
    s.phase == Publishing,
    s' = match reply {
      | Rejected => { ...s, phase: Failed }
      | AppliedWithoutReply => { ...s, release: Published, phase: Failed }
      | Acknowledged => { ...s, release: Published, phase: Succeeded }
    },
  }

  action step = {
    nondet name = files.oneOf()
    nondet outcome = Set(Unchanged, RemovedThenFailed, LeftStarter, StoredWithoutReply, Uploaded, UploadedChanged).oneOf()
    nondet reply = Set(Rejected, AppliedWithoutReply, Acknowledged).oneOf()
    nondet ok = Set(false, true).oneOf()
    any { inspect, create(reply), addUnverifiedLocalAsset, transfer(name, outcome), finishUpload, lookupId(ok),
      checkDraftAssets(ok, false), publish(reply) }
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
    | InspectingAssets => checkDraftAssets(true, false)
    | Publishing => publish(if (s.attempts == 1) patchReply else Acknowledged)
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
    (s.phase == Succeeded) implies s.release == Published,
    (s.release == Published) implies complete,
    s.acknowledged.subseteq(s.completed) and s.completed.subseteq(files),
    s.acknowledged.forall(name => s.assets.get(name).in(Set(Verified, Changed))),
    s.phase.in(Set(LookingUpId, InspectingAssets, Publishing)) implies s.acknowledged == files,
    (s.phase == Publishing) implies complete,
  }
}
