// The second observation checks the pinned release and its current asset IDs.
// The release can still change after that observation.
module PyPIReleaseSource {
  type Status = FullRelease | Prerelease | Draft | Retagged | Unavailable
  type Phase = Idle | Downloading | CheckingRelease | Ready | Staged | Failed
  type Snapshot = { releaseId: int, status: Status, assetIds: List[int] }
  type State = { phase: Phase, remote: Snapshot, selected: Snapshot,
    received: List[int], confirmation: Snapshot }

  pure val original: Snapshot = { releaseId: 42, status: FullRelease, assetIds: [101, 102] }
  pure val unknown: Snapshot = { releaseId: 0, status: Unavailable, assetIds: [] }
  pure val switched: Snapshot = { releaseId: 99, status: FullRelease, assetIds: [201, 202] }
  pure val assetChanged: Snapshot = { ...original, assetIds: [101, 202] }
  pure val prerelease: Snapshot = { ...original, status: Prerelease }

  var s: State
  action init = s' = { phase: Idle, remote: original, selected: unknown,
    received: [], confirmation: unknown }

  action changeRemote(snapshot: Snapshot): bool = all {
    s.phase.in(Set(Idle, Downloading, CheckingRelease, Ready)),
    s' = { ...s, remote: snapshot },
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
        phase: if (index + 1 == s.selected.assetIds.length()) CheckingRelease else Downloading }
      else { ...s, phase: Failed },
  }

  action confirm(trustInitial: bool): bool = all {
    s.phase == CheckingRelease,
    s' = { ...s, confirmation: s.remote,
      phase: if (trustInitial or s.remote == s.selected) Ready else Failed },
  }

  action stage = all {
    s.phase == Ready,
    s' = { ...s, phase: Staged },
  }

  action step = {
    nondet snapshot = Set(original, switched, assetChanged, prerelease, unknown,
      { ...original, status: Draft }, { ...original, status: Retagged }).oneOf()
    nondet ok = Set(true, false).oneOf()
    any { changeRemote(snapshot), selectRelease, fetch(false, ok), confirm(false), stage, s' = s }
  }

  action changedDuringDownload(trustInitial: bool): bool = match s.phase {
    | Idle => selectRelease
    | Downloading => if (s.remote == original) changeRemote(prerelease) else fetch(false, true)
    | CheckingRelease => confirm(trustInitial)
    | Ready => stage
    | _ => s' = s
  }

  action refusesChangedReleaseStep = changedDuringDownload(false)
  action trustsInitialReleaseStep = changedDuringDownload(true)

  val Safety = all {
    s.received.length() <= s.selected.assetIds.length(),
    s.received.indices().forall(index => s.received[index] == s.selected.assetIds[index]),
    s.phase.in(Set(Ready, Staged)) implies
      s.received == s.selected.assetIds and s.confirmation == s.selected and
      s.confirmation.status == FullRelease,
  }
}
