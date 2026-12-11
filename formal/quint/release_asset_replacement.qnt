// An earlier inventory selected an existing asset by name and ID.
// The release read and deletion are separate requests.
module ReleaseAssetReplacement {
  type Snapshot = PlannedMismatch | VerifiedAsset | VerifiedWithNewID
    | MissingAsset | RenamedAsset | DifferentMismatch | InvalidRows
  type Decision = Undecided | KeepAsset | UploadOnly | ReplaceAsset | StopRepair
  type Phase = Idle | NeedsRead | Observed | Decided | Finished
  type State = { phase: Phase, remote: Snapshot, observed: Snapshot,
    decision: Decision, sentDelete: bool }

  var s: State
  action init = s' = { phase: Idle, remote: PlannedMismatch, observed: PlannedMismatch,
    decision: Undecided, sentDelete: false }

  action begin = all {
    s.phase == Idle,
    s' = { ...s, phase: NeedsRead },
  }

  action changeRemote(snapshot: Snapshot): bool = all {
    s.phase.in(Set(NeedsRead, Observed, Decided)),
    s' = { ...s, remote: snapshot },
  }

  action read = all {
    s.phase == NeedsRead,
    s' = { ...s, phase: Observed, observed: s.remote },
  }

  pure def replacementDecision(snapshot: Snapshot): Decision = match snapshot {
    | PlannedMismatch => ReplaceAsset
    | VerifiedAsset => KeepAsset
    | VerifiedWithNewID => KeepAsset
    | MissingAsset => UploadOnly
    | RenamedAsset => UploadOnly
    | DifferentMismatch => StopRepair
    | InvalidRows => StopRepair
  }

  action decide(trustOldPlan: bool): bool = all {
    s.phase == Observed,
    s' = { ...s, phase: Decided,
      decision: if (trustOldPlan) ReplaceAsset else replacementDecision(s.observed) },
  }

  action finish = all {
    s.phase == Decided,
    s' = { ...s, phase: Finished, sentDelete: s.decision == ReplaceAsset },
  }

  action step = {
    nondet snapshot = Set(PlannedMismatch, VerifiedAsset, VerifiedWithNewID, MissingAsset,
      RenamedAsset, DifferentMismatch, InvalidRows).oneOf()
    any { begin, changeRemote(snapshot), read, decide(false), finish, s' = s }
  }

  action renamed(trustOldPlan: bool): bool = match s.phase {
    | Idle => begin
    | NeedsRead => if (s.remote == PlannedMismatch) changeRemote(RenamedAsset) else read
    | Observed => decide(trustOldPlan)
    | Decided => finish
    | Finished => s' = s
  }

  action preservesRenamedAssetStep = renamed(false)
  action reusesOldReplacementPlanStep = renamed(true)

  val Safety = all {
    (s.decision == ReplaceAsset or s.sentDelete) implies s.observed == PlannedMismatch,
    s.phase.in(Set(Decided, Finished)) implies all {
      s.observed.in(Set(VerifiedAsset, VerifiedWithNewID)) implies s.decision == KeepAsset,
      s.observed.in(Set(MissingAsset, RenamedAsset)) implies s.decision == UploadOnly,
      s.observed.in(Set(DifferentMismatch, InvalidRows)) implies s.decision == StopRepair,
    },
  }
}
