module PyPIDraftIdentityTest {
  import PyPIDraftIdentity.* from "./pypi_draft_identity"

  action checked = createDraft.then(inspectSource(true))
  action complete = checked.then(renameExclusive).then(inspectOutput(true))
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
    .then(replaceDraft(OtherDirectory)).then(renameExclusive).then(inspectOutput(true))
    .expect(s.output == OtherDirectory and not(s.accepted) and Safety)
    .then(createDraft.fail())

  run replacingPublishedPathBeforeReadbackDoesNotAuthorizeTest = init.then(checked)
    .then(renameExclusive).then(replaceInstalled(DirectoryLink)).then(inspectOutput(true))
    .expect(s.output == DirectoryLink and s.draft == Missing and not(s.accepted) and Safety)

  run acceptingRenameWithoutReadbackViolatesSafetyTest = init.then(checked)
    .then(renameExclusive).then(replaceInstalled(DirectoryLink)).then(inspectOutput(false))
    .expect(s.accepted and not(Safety))

  run destinationContenderIsPreservedTest = init.then(checked).then(contend)
    .then(renameExclusive).expect(s.output == OtherDirectory and not(s.accepted) and Safety)
}
