// An earlier inventory selected an existing asset by name and ID.
// The release read and deletion are separate requests.
module ReleaseAssetReplacement {
  type Snapshot = PlannedMismatch | VerifiedAsset | VerifiedWithNewID
    | MissingAsset | RenamedAsset | DifferentMismatch | InvalidRows | Unavailable
  type Decision = Undecided | KeepAsset | UploadOnly | ReplaceAsset | StopRepair
  type DeleteReply = Acknowledged | AppliedWithoutReply | Refused
  type Phase = Idle | NeedsRead | Observed | Decided | CheckingDeletion | Finished
  type State = { phase: Phase, remote: Snapshot, observed: Snapshot,
    decision: Decision, sentDelete: bool, targetAtDelete: Snapshot, reply: DeleteReply,
    recoveryObservation: Snapshot, uploadAllowed: bool }

  var s: State
  action init = s' = { phase: Idle, remote: PlannedMismatch, observed: PlannedMismatch,
    decision: Undecided, sentDelete: false, targetAtDelete: PlannedMismatch, reply: Acknowledged,
    recoveryObservation: PlannedMismatch, uploadAllowed: false }

  action begin = all {
    s.phase == Idle,
    s' = { ...s, phase: NeedsRead },
  }

  action changeRemote(snapshot: Snapshot): bool = all {
    s.phase.in(Set(NeedsRead, Observed, Decided, CheckingDeletion)),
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
    | Unavailable => StopRepair
  }

  action decide(trustOldPlan: bool): bool = all {
    s.phase == Observed,
    s' = { ...s, phase: Decided,
      decision: if (trustOldPlan) ReplaceAsset else replacementDecision(s.observed) },
  }

  action finishWithoutDelete = all {
    s.phase == Decided and s.decision != ReplaceAsset,
    s' = { ...s, phase: Finished, uploadAllowed: s.decision == UploadOnly },
  }

  action sendDelete(reply: DeleteReply): bool = all {
    s.phase == Decided and s.decision == ReplaceAsset,
    val removed = reply != Refused and s.remote.in(Set(PlannedMismatch, VerifiedAsset, RenamedAsset))
    s' = { ...s, sentDelete: true, targetAtDelete: s.remote, reply: reply,
      phase: if (reply == Acknowledged) Finished else CheckingDeletion,
      remote: if (removed) MissingAsset else s.remote,
      uploadAllowed: reply == Acknowledged },
  }

  action reconcileDelete(assumeAbsent: bool): bool = all {
    s.phase == CheckingDeletion,
    s' = { ...s, phase: Finished, recoveryObservation: s.remote,
      uploadAllowed: assumeAbsent or replacementDecision(s.remote) == UploadOnly },
  }

  action finish =
    if (s.decision == ReplaceAsset) sendDelete(Acknowledged) else finishWithoutDelete

  action step = {
    nondet snapshot = Set(PlannedMismatch, VerifiedAsset, VerifiedWithNewID, MissingAsset,
      RenamedAsset, DifferentMismatch, InvalidRows, Unavailable).oneOf()
    any {
      begin, changeRemote(snapshot), read, decide(false), finishWithoutDelete,
      { nondet reply = Set(Acknowledged, AppliedWithoutReply, Refused).oneOf()
        sendDelete(reply) },
      reconcileDelete(false), s' = s,
    }
  }

  action renamed(trustOldPlan: bool): bool = match s.phase {
    | Idle => begin
    | NeedsRead => if (s.remote == PlannedMismatch) changeRemote(RenamedAsset) else read
    | Observed => decide(trustOldPlan)
    | Decided => finish
    | CheckingDeletion => reconcileDelete(false)
    | Finished => s' = s
  }

  action preservesRenamedAssetStep = renamed(false)
  action reusesOldReplacementPlanStep = renamed(true)

  action recoversLostDeleteReplyStep = match s.phase {
    | Idle => begin
    | NeedsRead => read
    | Observed => decide(false)
    | Decided => sendDelete(AppliedWithoutReply)
    | CheckingDeletion => reconcileDelete(false)
    | Finished => s' = s
  }

  val Safety = all {
    (s.decision == ReplaceAsset or s.sentDelete) implies s.observed == PlannedMismatch,
    s.phase.in(Set(Decided, CheckingDeletion, Finished)) implies all {
      s.observed.in(Set(VerifiedAsset, VerifiedWithNewID)) implies s.decision == KeepAsset,
      s.observed.in(Set(MissingAsset, RenamedAsset)) implies s.decision == UploadOnly,
      s.observed.in(Set(DifferentMismatch, InvalidRows, Unavailable)) implies s.decision == StopRepair,
    },
    (s.sentDelete and s.reply != Acknowledged and s.uploadAllowed) implies
      s.recoveryObservation.in(Set(MissingAsset, RenamedAsset)),
  }
}
