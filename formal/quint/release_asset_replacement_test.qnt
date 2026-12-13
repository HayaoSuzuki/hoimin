module ReleaseAssetReplacementTest {
  import ReleaseAssetReplacement.* from "./release_asset_replacement"

  run sameNonmatchingAssetCanBeReplacedTest = init.then(begin).then(read)
    .then(decide(false)).then(finish)
    .expect(s.sentDelete and s.decision == ReplaceAsset and Safety)

  run renamedAssetAllowsUploadWithoutDeleteTest = init.then(begin).then(changeRemote(RenamedAsset))
    .then(read).then(decide(false)).then(finish)
    .expect(not(s.sentDelete) and s.decision == UploadOnly and Safety)

  run verifiedAssetWithDifferentIDIsKeptTest = init.then(begin).then(changeRemote(VerifiedWithNewID))
    .then(read).then(decide(false)).then(finish)
    .expect(not(s.sentDelete) and s.decision == KeepAsset and Safety)

  run differentNonmatchingIDStopsRepairTest = init.then(begin).then(changeRemote(DifferentMismatch))
    .then(read).then(decide(false)).then(finish)
    .expect(not(s.sentDelete) and s.decision == StopRepair and Safety)

  run oldPlanDeletesRenamedAssetTest = init.then(begin).then(changeRemote(RenamedAsset))
    .then(read).then(decide(true)).then(finish)
    .expect(s.sentDelete and not(Safety))

  run renameAfterTheReadIsStillPossibleTest = init.then(begin).then(read)
    .then(changeRemote(RenamedAsset)).then(decide(false)).then(finish)
    .expect(s.targetAtDelete == RenamedAsset and s.sentDelete and Safety)

  action plannedDelete = init.then(begin).then(read).then(decide(false))

  run missingReplyCanRecoverWithConfirmedAbsenceTest = plannedDelete
    .then(sendDelete(AppliedWithoutReply))
    .expect(s.sentDelete and not(s.uploadAllowed) and s.phase == CheckingDeletion and Safety)
    .then(reconcileDelete(false))
    .expect(s.recoveryObservation == MissingAsset and s.uploadAllowed and Safety)

  run refusedDeleteLeavesExistingAssetInPlaceTest = plannedDelete
    .then(sendDelete(Refused)).then(reconcileDelete(false))
    .expect(s.recoveryObservation == PlannedMismatch and not(s.uploadAllowed) and Safety)

  run verifiedReplacementDuringRecoveryIsPreservedTest = plannedDelete
    .then(sendDelete(AppliedWithoutReply)).then(changeRemote(VerifiedWithNewID))
    .then(reconcileDelete(false))
    .expect(s.recoveryObservation == VerifiedWithNewID and not(s.uploadAllowed) and Safety)

  run unavailableRecoveryReadBlocksUploadTest = plannedDelete
    .then(sendDelete(AppliedWithoutReply)).then(changeRemote(Unavailable))
    .then(reconcileDelete(false)).expect(not(s.uploadAllowed) and Safety)

  run assumingAbsenceAfterDeleteErrorViolatesSafetyTest = plannedDelete
    .then(sendDelete(Refused)).then(reconcileDelete(true))
    .expect(s.uploadAllowed and not(Safety))
}
