// Release metadata and the Git tag are independent, point-in-time observations.
module PyPIReleaseSource {
  type Status = FullRelease | Prerelease | Draft | Retagged | Unavailable
  type Commit = CheckoutCommit | DifferentCommit | NoCommit
  type Manifest = PublishedManifest | ReorderedManifest | ReplacementManifest | NoManifest
  type Wheel = PublishedWheel | ReorderedWheel | ReplacementWheel | NoWheel
  type Phase = Idle | Downloading | CheckingRelease | CheckingTag | Ready |
    Prepared | FindingAttestation | Copying | Staged | Failed
  type Snapshot = { releaseId: int, status: Status, assetIds: List[int], manifest: Manifest, wheel: Wheel }
  type State = { phase: Phase, remote: Snapshot, selected: Snapshot,
    received: List[int], confirmation: Snapshot, remoteCommit: Commit, tagObservation: Commit,
    expectedManifest: Manifest, manifestBytes: Manifest, usedManifest: Manifest,
    downloadedWheel: Wheel, approvedWheel: Wheel, preparedWheel: Wheel,
    requestedSubject: Wheel, verifiedSubject: Wheel, copiedWheel: Wheel }

  pure val original: Snapshot = { releaseId: 42, status: FullRelease, assetIds: [101, 102],
    manifest: PublishedManifest, wheel: PublishedWheel }
  // Equal platform coverage does not make the two filenames interchangeable
  // after the GitHub inventory and manifest have been selected.
  pure val reordered: Snapshot = { ...original, manifest: ReorderedManifest, wheel: ReorderedWheel }
  pure val unknown: Snapshot = { releaseId: 0, status: Unavailable, assetIds: [],
    manifest: NoManifest, wheel: NoWheel }
  pure val replaced: Snapshot = { ...original, assetIds: [201, 202],
    manifest: ReplacementManifest, wheel: ReplacementWheel }
  pure val switched: Snapshot = { ...replaced, releaseId: 99 }
  pure val assetChanged: Snapshot = { ...original, assetIds: [101, 202] }
  pure val prerelease: Snapshot = { ...original, status: Prerelease }

  var s: State
  pure def initialState(expected: Manifest): State =
    { phase: Idle, remote: original, selected: unknown,
      received: [], confirmation: unknown, remoteCommit: CheckoutCommit, tagObservation: NoCommit,
      expectedManifest: expected, manifestBytes: NoManifest, usedManifest: NoManifest,
      downloadedWheel: NoWheel, approvedWheel: NoWheel, preparedWheel: NoWheel,
      requestedSubject: NoWheel, verifiedSubject: NoWheel, copiedWheel: NoWheel }

  action init = s' = initialState(PublishedManifest)
  action initManual = s' = initialState(NoManifest)

  action changeRemote(snapshot: Snapshot): bool = all {
    s.phase.in(Set(Idle, Downloading, CheckingRelease, CheckingTag, Ready, Prepared, FindingAttestation, Copying)),
    s' = { ...s, remote: snapshot },
  }

  action changeTagCommit(commit: Commit): bool = all {
    s.phase.in(Set(Idle, Downloading, CheckingRelease, CheckingTag, Ready, Prepared, FindingAttestation, Copying)),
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
        downloadedWheel: if (index == 1) source.wheel else s.downloadedWheel,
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

  pure def wheelFor(manifest: Manifest): Wheel = match manifest {
    | PublishedManifest => PublishedWheel
    | ReorderedManifest => ReorderedWheel
    | ReplacementManifest => ReplacementWheel
    | NoManifest => NoWheel
  }

  action prepareWheel(omitManifestPin: bool): bool = all {
    s.phase == Ready,
    val approved = wheelFor(s.manifestBytes)
    val matches = approved != NoWheel and approved == s.downloadedWheel and
      (omitManifestPin or s.expectedManifest == NoManifest or s.expectedManifest == s.manifestBytes)
    s' = { ...s, usedManifest: s.manifestBytes, approvedWheel: approved, preparedWheel: s.downloadedWheel,
      phase: if (matches) Prepared else Failed },
  }

  action replacePreparedWheel(wheel: Wheel): bool = all {
    s.phase.in(Set(Prepared, FindingAttestation, Copying)),
    s' = { ...s, preparedWheel: wheel },
  }

  action beginAttestation(trustRehashedWheel: bool): bool = all {
    s.phase == Prepared,
    val expected = if (trustRehashedWheel) s.preparedWheel else s.approvedWheel
    s' = { ...s, requestedSubject: expected,
      phase: if (expected != NoWheel and expected == s.preparedWheel) FindingAttestation else Failed },
  }

  action verifyAttestation(subject: Wheel): bool = all {
    s.phase == FindingAttestation,
    val matches = subject != NoWheel and subject == s.requestedSubject and subject == s.preparedWheel
    s' = { ...s, verifiedSubject: subject, phase: if (matches) Copying else Failed },
  }

  action finishCopy(copied: Wheel): bool = all {
    s.phase == Copying,
    s' = { ...s, copiedWheel: copied, phase: if (copied == s.requestedSubject) Staged else Failed },
  }

  action advanceStaging(omitManifestPin: bool): bool = match s.phase {
    | Ready => prepareWheel(omitManifestPin)
    | Prepared => beginAttestation(false)
    | FindingAttestation => verifyAttestation(s.preparedWheel)
    | Copying => finishCopy(s.preparedWheel)
    | _ => s' = s
  }

  action step = any {
    {
      nondet snapshot = Set(original, reordered, switched, replaced, assetChanged, prerelease, unknown,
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
      nondet manifest = Set(PublishedManifest, ReorderedManifest, ReplacementManifest, NoManifest).oneOf()
      replaceLocalManifest(manifest)
    },
    prepareWheel(false),
    {
      nondet wheel = Set(PublishedWheel, ReorderedWheel, ReplacementWheel, NoWheel).oneOf()
      replacePreparedWheel(wheel)
    },
    beginAttestation(false),
    {
      nondet subject = Set(PublishedWheel, ReorderedWheel, ReplacementWheel, NoWheel).oneOf()
      verifyAttestation(subject)
    },
    {
      nondet copied = Set(PublishedWheel, ReorderedWheel, ReplacementWheel, NoWheel).oneOf()
      finishCopy(copied)
    },
    s' = s,
  }

  action changedDuringDownload(trustInitial: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => if (s.remote == original) changeRemote(prerelease) else fetch(false, true)
    | CheckingRelease => confirm(trustInitial)
    | CheckingTag => confirmTag(false)
    | _ => advanceStaging(false)
  }

  action movedTagDuringDownload(trustCheckout: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => if (s.remoteCommit == CheckoutCommit) changeTagCommit(DifferentCommit) else fetch(false, true)
    | CheckingRelease => confirm(false)
    | CheckingTag => confirmTag(trustCheckout)
    | _ => advanceStaging(false)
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
    | _ => advanceStaging(omitManifestPin)
  }

  action refusesReplacedManifestStep = replacedBeforePreparation(false)
  action trustsReplacementManifestStep = replacedBeforePreparation(true)

  action changedPreparedWheel(trustRehashedWheel: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => fetch(false, true)
    | CheckingRelease => confirm(false)
    | CheckingTag => confirmTag(false)
    | Prepared => if (s.preparedWheel == PublishedWheel) replacePreparedWheel(ReplacementWheel)
      else beginAttestation(trustRehashedWheel)
    | _ => advanceStaging(false)
  }

  action refusesChangedPreparedWheelStep = changedPreparedWheel(false)
  action trustsRehashedWheelStep = changedPreparedWheel(true)

  val Safety = all {
    s.received.length() <= s.selected.assetIds.length(),
    s.received.indices().forall(index => s.received[index] == s.selected.assetIds[index]),
    s.phase.in(Set(CheckingTag, Ready, Prepared, FindingAttestation, Copying, Staged)) implies
      s.received == s.selected.assetIds and s.confirmation == s.selected and
      s.confirmation.status == FullRelease,
    s.phase.in(Set(Ready, Prepared, FindingAttestation, Copying, Staged)) implies s.tagObservation == CheckoutCommit,
    s.phase == Staged implies
      s.usedManifest != NoManifest and (s.expectedManifest == NoManifest or s.usedManifest == s.expectedManifest) and
        s.approvedWheel == wheelFor(s.usedManifest) and
        s.verifiedSubject == s.approvedWheel and s.copiedWheel == s.approvedWheel,
  }
}
