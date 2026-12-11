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
    .expect(s.remote == RenamedAsset and s.sentDelete and Safety)
}
