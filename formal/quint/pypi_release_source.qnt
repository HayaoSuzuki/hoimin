// Release metadata and the Git tag are independent, point-in-time observations.
module PyPIReleaseSource {
  type Status = FullRelease | Prerelease | Draft | Retagged | Unavailable
  type Commit = CheckoutCommit | DifferentCommit | NoCommit
  type Manifest = PublishedManifest | ReplacementManifest | NoManifest
  type Phase = Idle | Downloading | CheckingRelease | CheckingTag | Ready | Staged | Failed
  type Snapshot = { releaseId: int, status: Status, assetIds: List[int], manifest: Manifest }
  type State = { phase: Phase, remote: Snapshot, selected: Snapshot,
    received: List[int], confirmation: Snapshot, remoteCommit: Commit, tagObservation: Commit,
    expectedManifest: Manifest, manifestBytes: Manifest, usedManifest: Manifest }

  pure val original: Snapshot = { releaseId: 42, status: FullRelease, assetIds: [101, 102],
    manifest: PublishedManifest }
  pure val unknown: Snapshot = { releaseId: 0, status: Unavailable, assetIds: [], manifest: NoManifest }
  pure val replaced: Snapshot = { ...original, assetIds: [201, 202], manifest: ReplacementManifest }
  pure val switched: Snapshot = { ...replaced, releaseId: 99 }
  pure val assetChanged: Snapshot = { ...original, assetIds: [101, 202] }
  pure val prerelease: Snapshot = { ...original, status: Prerelease }

  var s: State
  pure def initialState(expected: Manifest): State =
    { phase: Idle, remote: original, selected: unknown,
      received: [], confirmation: unknown, remoteCommit: CheckoutCommit, tagObservation: NoCommit,
      expectedManifest: expected, manifestBytes: NoManifest, usedManifest: NoManifest }

  action init = s' = initialState(PublishedManifest)
  action initManual = s' = initialState(NoManifest)

  action changeRemote(snapshot: Snapshot): bool = all {
    s.phase.in(Set(Idle, Downloading, CheckingRelease, CheckingTag, Ready)),
    s' = { ...s, remote: snapshot },
  }

  action changeTagCommit(commit: Commit): bool = all {
    s.phase.in(Set(Idle, Downloading, CheckingRelease, CheckingTag, Ready)),
    s' = { ...s, remoteCommit: commit },
  }

  action selectRelease = all {
    s.phase == Idle,
    val eligible = s.remote.status == FullRelease and s.remote.assetIds.length() == original.assetIds.length()
    s' = { ...s, selected: s.remote, phase: if (eligible) Downloading else Failed },
  }

  action fetch(useTag: bool, digestMatches: bool): bool = all {
    s.phase == Downloading,
    val source = if (useTag) s.remote else s.selected
    val index = s.received.length()
    s' = if (digestMatches and index < source.assetIds.length())
      { ...s, received: s.received.append(source.assetIds[index]),
        manifestBytes: if (index == 0) source.manifest else s.manifestBytes,
        phase: if (index + 1 == s.selected.assetIds.length()) CheckingRelease else Downloading }
      else { ...s, phase: Failed },
  }

  action confirm(trustInitial: bool): bool = all {
    s.phase == CheckingRelease,
    s' = { ...s, confirmation: s.remote,
      phase: if (trustInitial or s.remote == s.selected) CheckingTag else Failed },
  }

  action confirmTag(trustCheckout: bool): bool = all {
    s.phase == CheckingTag,
    s' = { ...s, tagObservation: s.remoteCommit,
      phase: if (trustCheckout or s.remoteCommit == CheckoutCommit) Ready else Failed },
  }

  action replaceLocalManifest(manifest: Manifest): bool = all {
    s.phase == Ready,
    s' = { ...s, manifestBytes: manifest },
  }

  action stageWithPolicy(omitManifestPin: bool): bool = all {
    s.phase == Ready,
    val matches = s.manifestBytes != NoManifest and
      (omitManifestPin or s.expectedManifest == NoManifest or s.expectedManifest == s.manifestBytes)
    s' = { ...s, usedManifest: s.manifestBytes, phase: if (matches) Staged else Failed },
  }

  action stage = stageWithPolicy(false)

  action step = any {
    {
      nondet snapshot = Set(original, switched, replaced, assetChanged, prerelease, unknown,
        { ...original, status: Draft }, { ...original, status: Retagged }).oneOf()
      changeRemote(snapshot)
    },
    {
      nondet commit = Set(CheckoutCommit, DifferentCommit, NoCommit).oneOf()
      changeTagCommit(commit)
    },
    selectRelease,
    {
      nondet ok = Set(true, false).oneOf()
      fetch(false, ok)
    },
    confirm(false), confirmTag(false),
    {
      nondet manifest = Set(PublishedManifest, ReplacementManifest, NoManifest).oneOf()
      replaceLocalManifest(manifest)
    },
    stage, s' = s,
  }

  action changedDuringDownload(trustInitial: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => if (s.remote == original) changeRemote(prerelease) else fetch(false, true)
    | CheckingRelease => confirm(trustInitial)
    | CheckingTag => confirmTag(false)
    | Ready => stage
    | _ => s' = s
  }

  action movedTagDuringDownload(trustCheckout: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => if (s.remoteCommit == CheckoutCommit) changeTagCommit(DifferentCommit) else fetch(false, true)
    | CheckingRelease => confirm(false)
    | CheckingTag => confirmTag(trustCheckout)
    | Ready => stage
    | _ => s' = s
  }

  action refusesChangedReleaseStep = changedDuringDownload(false)
  action trustsInitialReleaseStep = changedDuringDownload(true)
  action refusesMovedTagStep = movedTagDuringDownload(false)
  action trustsCheckoutTagStep = movedTagDuringDownload(true)

  action replacedBeforePreparation(omitManifestPin: bool): bool = match s.phase {
    | Idle => if (s.remote == original) changeRemote(replaced) else selectRelease
    | Downloading => fetch(false, true)
    | CheckingRelease => confirm(false)
    | CheckingTag => confirmTag(false)
    | Ready => stageWithPolicy(omitManifestPin)
    | _ => s' = s
  }

  action refusesReplacedManifestStep = replacedBeforePreparation(false)
  action trustsReplacementManifestStep = replacedBeforePreparation(true)

  val Safety = all {
    s.received.length() <= s.selected.assetIds.length(),
    s.received.indices().forall(index => s.received[index] == s.selected.assetIds[index]),
    s.phase.in(Set(CheckingTag, Ready, Staged)) implies
      s.received == s.selected.assetIds and s.confirmation == s.selected and
      s.confirmation.status == FullRelease,
    s.phase.in(Set(Ready, Staged)) implies s.tagObservation == CheckoutCommit,
    s.phase == Staged implies
      s.usedManifest != NoManifest and (s.expectedManifest == NoManifest or s.usedManifest == s.expectedManifest),
  }
}
