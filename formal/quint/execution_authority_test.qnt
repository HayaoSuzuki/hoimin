module ExecutionAuthorityTest {
  import ExecutionAuthorityModel(ALLOW_REPORT_AS_PLAN = false).* from "./execution_authority"

  pure val approvedVerify = Approved(scopeFor(Verify, saved))
  action prepareTrustedVerify = supply(Verify, saved, approvedVerify).then(admit).then(prepare(true, false))

  run externalReportCanBeViewedWithoutTrustTest = init
    .then(supply(Progress, report, NoAuthority)).then(inspect)
    .expect(s.phase == Viewed and s.permit == NoAuthority and Safety)

  run reportCannotBorrowExecutionApprovalFromPlanTest = init
    .then(supply(Verify, report, approvedVerify)).then(admit)
    .expect(rejectedReport and s.permit == NoAuthority and s.baseline == NotStarted)

  run reviewPlanCannotGrantExecutionTest = init
    .then(supply(Review, saved, Approved(scopeFor(Review, saved)))).then(admit)
    .expect(s.phase == Refused and s.permit == NoAuthority and s.baseline == NotStarted)

  run previewCannotGrantExecutionTest = init
    .then(supply(Preview, saved, Approved(scopeFor(Preview, saved)))).then(inspect)
    .expect(s.phase == Viewed and s.permit == NoAuthority and s.baseline == NotStarted)

  run previewRequiresCallerTrustBeforeCheckingProjectTest = init
    .then(supply(Preview, saved, NoAuthority)).then(inspect.fail())

  run validPlanAloneDoesNotSupplyCallerTrustTest = init
    .then(supply(Verify, { ...saved, claimsTrusted: true }, NoAuthority)).then(admit)
    .expect(s.phase == Refused and s.baseline == NotStarted)

  run approvalBindsExactPlanAndSettingsTest = {
    nondet input = Set(otherPlan, { ...saved, settings: changedArgv },
      { ...saved, settings: changedProject }, { ...saved, settings: changedPolicy }).oneOf()
    init.then(supply(Verify, input, approvedVerify)).then(admit)
      .expect(s.phase == Refused and s.baseline == NotStarted)
  }

  run sameIdWithChangedDescriptorCannotStartBaselineTest = init
    .then(supply(Verify, editedPlan, Approved(scopeFor(Verify, editedPlan))))
    .then(admit).then(prepare(true, false))
    .expect(s.input.candidate.id == discovered.id and rejectedDescriptor and s.baseline == NotStarted)

  run changedProjectEvidenceCannotStartBaselineTest = init
    .then(supply(Verify, saved, approvedVerify)).then(admit).then(prepare(false, false))
    .expect(s.phase == Refused and s.baseline == NotStarted)

  run callerSettingsDriveTrustedRunTest = init
    .then(supply(Run, direct, Approved(scopeFor(Run, direct)))).then(admit).then(prepare(false, false))
    .then(startBaseline(localSettings)).then(applyCandidate(LocalAnalyzer, discovered, true))
    .then(startMutant(localSettings)).expect(s.phase == Done and Safety)

  run checkedPlanDrivesTrustedVerifyTest = init
    .then(prepareTrustedVerify).then(startBaseline(localSettings))
    .then(applyCandidate(LocalAnalyzer, discovered, true)).then(startMutant(localSettings))
    .expect(verifiedExecution and Safety)

  run reduceUsesCheckedCallerPlanTest = init
    .then(supply(Reduce, saved, Approved(scopeFor(Reduce, saved)))).then(admit).then(prepare(true, false))
    .then(startBaseline(localSettings)).expect(s.baseline == Started(localSettings) and Safety)

  run substitutedHandoffSettingsCannotLaunchTest = init
    .then(prepareTrustedVerify).then(startBaseline(changedArgv))
    .expect(s.phase == Refused and s.baseline == NotStarted)

  run artifactTextCannotBeAppliedTest = init
    .then(prepareTrustedVerify).then(startBaseline(localSettings))
    .then(applyCandidate(ArtifactText, discovered, true))
    .expect(s.phase == Refused and s.patch == NoPatch and s.mutant == NotStarted)

  run changedWorkerTargetCannotBePatchedTest = init
    .then(prepareTrustedVerify).then(startBaseline(localSettings))
    .then(applyCandidate(LocalAnalyzer, discovered, false))
    .expect(s.phase == Refused and s.patch == NoPatch and s.mutant == NotStarted)

  run substitutedMutantSettingsCannotLaunchTest = init
    .then(prepareTrustedVerify).then(startBaseline(localSettings))
    .then(applyCandidate(LocalAnalyzer, discovered, true)).then(startMutant(changedPolicy))
    .expect(s.phase == Refused and s.baseline == Started(localSettings) and s.mutant == NotStarted)
}
