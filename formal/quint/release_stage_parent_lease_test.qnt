module ReleaseStageParentLeaseTest {
  import ReleaseStageParentLease.* from "./release_stage_parent_lease"

  run unchangedParentAdmitsDraftTest =
    init.then(checkLease).then(recover(true)).then(checkBeforeCreate).then(create(true))
      .then(admit).expect(s.admitted and s.recoveredIn == Leased and Safety)

  run staleLeaseRefusesRecoveryTest =
    init.then(replaceParent).then(checkLease)
      .expect(s.recoveredIn == NoneSelected and s.phase == Finished and Safety)

  run replacementDuringRecoveryStaysUntouchedTest =
    init.then(checkLease).then(replaceParent).then(recover(true)).then(checkBeforeCreate)
      .expect(s.recoveredIn == Leased and s.createdIn == NoneSelected and Safety)

  run replacementDuringMkdirStaysUntouchedTest =
    init.then(checkLease).then(recover(true)).then(checkBeforeCreate).then(replaceParent)
      .then(create(true)).then(admit).expect(s.createdIn == Leased and not(s.admitted) and Safety)

  run reopeningParentDuringRecoveryViolatesSafetyTest =
    init.then(checkLease).then(replaceParent).then(recover(false))
      .expect(s.recoveredIn == Replacement and not(Safety))

  run reopeningParentDuringMkdirViolatesSafetyTest =
    init.then(checkLease).then(recover(true)).then(checkBeforeCreate).then(replaceParent)
      .then(create(false)).expect(s.createdIn == Replacement and not(Safety))
}
