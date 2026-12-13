module PyPIDraftIdentityTest {
  import PyPIDraftIdentity.* from "./pypi_draft_identity"

  action checked = createDraft.then(inspectSource(true))
  action complete = checked.then(renameExclusive).then(inspectOutput(true, true))
  action replacedDraft = createDraft.then(replaceDraft(OtherDirectory)).then(inspectSource(true))

  run preparedIdentityReturnsSuccessTest = init.then(complete)
    .expect(s.accepted and s.output == Approved and Safety)

  run copiedLookalikeBlocksRetryTest = init.then(replacedDraft)
    .expect(s.phase == Done and s.draft == OtherDirectory and s.output == Missing and Safety)
    .then(createDraft.fail())

  run clearingTheRetainedPathAllowsRetryTest = init.then(replacedDraft)
    .then(externalRemoval).then(complete)
    .expect(s.accepted and Safety)

  run directoryLinkCannotReachRenameAfterPreflightTest = init.then(createDraft)
    .then(replaceDraft(DirectoryLink)).then(inspectSource(true))
    .expect(s.draft == DirectoryLink and s.output == Missing and not(s.accepted) and Safety)
    .then(renameExclusive.fail())

  run substitutionAfterSourceCheckFailsReadbackTest = init.then(checked)
    .then(replaceDraft(OtherDirectory)).then(renameExclusive).then(inspectOutput(true, true))
    .expect(s.output == OtherDirectory and not(s.accepted) and Safety)
    .then(createDraft.fail())

  run replacingPublishedPathBeforeReadbackDoesNotAuthorizeTest = init.then(checked)
    .then(renameExclusive).then(replaceInstalled(DirectoryLink)).then(inspectOutput(true, true))
    .expect(s.output == DirectoryLink and s.draft == Missing and not(s.accepted) and Safety)

  run acceptingRenameWithoutReadbackViolatesSafetyTest = init.then(checked)
    .then(renameExclusive).then(replaceInstalled(DirectoryLink)).then(inspectOutput(false, true))
    .expect(s.accepted and not(Safety))

  run destinationContenderIsPreservedTest = init.then(checked).then(contend)
    .then(renameExclusive).expect(s.output == OtherDirectory and not(s.accepted) and Safety)

  run relativeCreationPreservesReplacementParentTest = init.then(createDraft)
    .then(childCreateAfterParentSwap(true)).then(inspectSource(true))
    .expect(s.draft == DirectoryLink and not(s.peerWritten) and not(s.accepted) and Safety)

  run reopeningParentByNameViolatesSafetyTest = init.then(createDraft)
    .then(childCreateAfterParentSwap(false)).expect(s.peerWritten and not(Safety))

  run claimRefusesCopyAndCleanupOfDraftWithNewReceiptTest = init.then(createDraft)
    .then(replaceDraft(OtherDirectory)).then(createUsingReceipt(true)).then(discardUsingReceipt(true))
    .expect(s.draft == OtherDirectory and not(s.accepted) and Safety)

  run trustingReplacementReceiptForCopyViolatesSafetyTest = init.then(createDraft)
    .then(replaceDraft(OtherDirectory)).then(createUsingReceipt(false))
    .expect(s.peerWritten and not(Safety))

  run trustingReplacementReceiptForCleanupViolatesSafetyTest = init.then(createDraft)
    .then(replaceDraft(OtherDirectory)).then(createUsingReceipt(true)).then(discardUsingReceipt(false))
    .expect(s.peerDiscarded and not(Safety))

  run changedPayloadCanKeepItsDirectoryButCannotSucceedTest = init.then(checked)
    .then(changePayload).then(renameExclusive).then(inspectOutput(true, true))
    .expect(s.output == Approved and not(s.payloadMatches) and not(s.accepted) and Safety)

  run skippingPublishedDigestViolatesSafetyTest = init.then(checked)
    .then(renameExclusive).then(changePayload).then(inspectOutput(true, false))
    .expect(s.accepted and not(Safety))
}
