module ReleaseAssemblyOwnershipTest {
  import ReleaseAssemblyOwnership.* from "./release_assembly_ownership"

  action draftAwaitingValidation = openCopyDirectory.then(copyChild(true)).then(openValidationDirectory)
  action prepareDraft = draftAwaitingValidation.then(validateAssets(true))

  run validationKeepsOriginalDirectoryTest =
    init.then(draftAwaitingValidation).then(replaceDraft).then(validateAssets(true))
      .then(restoreDraft).then(checkDraft).then(renameDraft).then(confirmOutput(true))
      .expect(s.reported and s.validatedFrom == Owned and Safety)

  run pathnameValidationThenRestoreViolatesSafetyTest =
    init.then(draftAwaitingValidation).then(replaceDraft).then(validateAssets(false))
      .then(restoreDraft).then(checkDraft).then(renameDraft).then(confirmOutput(true))
      .expect(s.reported and s.validatedFrom == Foreign and not(Safety))

  run moveBeforeOpeningRefusesCopyTest =
    init.then(replaceDraft).then(openCopyDirectory)
      .expect(s.phase == Recovering and s.copiedTo == Missing and Safety)

  run moveAfterOpeningKeepsCopyInOwnedDraftTest =
    init.then(openCopyDirectory).then(replaceDraft).then(copyChild(true))
      .expect(s.draft == Foreign and s.copiedTo == Owned and Safety)

  run reopeningTheDraftPathViolatesSafetyTest =
    init.then(openCopyDirectory).then(replaceDraft).then(copyChild(false))
      .expect(s.copiedTo == Foreign and not(Safety))

  run unchangedDraftPublishesTest =
    init.then(prepareDraft).then(checkDraft).then(renameDraft).then(confirmOutput(true)).then(recoverDraft(true))
      .expect(s.reported and s.output == Owned and Safety)

  run changedDraftIsPreservedTest =
    init.then(prepareDraft).then(replaceDraft).then(checkDraft).then(recoverDraft(true))
      .expect(not(s.reported) and s.draft == Foreign and Safety)

  run changeBetweenPrecheckAndRenameIsDetectedTest =
    init.then(prepareDraft).then(checkDraft).then(replaceDraft).then(renameDraft).then(confirmOutput(true))
      .expect(not(s.reported) and s.output == Foreign and Safety)

  run changeAfterRenameIsDetectedTest =
    init.then(prepareDraft).then(checkDraft).then(renameDraft).then(replaceOutput).then(confirmOutput(true))
      .expect(not(s.reported) and s.output == Foreign and Safety)

  run trustingRenameViolatesSafetyTest =
    init.then(prepareDraft).then(checkDraft).then(renameDraft).then(replaceOutput).then(confirmOutput(false))
      .expect(s.reported and not(Safety))

  run reclaimingUnownedDraftViolatesSafetyTest =
    init.then(interrupt).then(replaceDraft).then(recoverDraft(false))
      .expect(s.removed == Foreign and not(Safety))

  run moveWhileRecoveringPreservesReplacementTest =
    init.then(interrupt).then(recoverDraft(true)).then(replaceDraft).then(removeOpenedDraft(true))
      .expect(s.removed == Owned and s.draft == Foreign and Safety)

  run pathnameCleanupViolatesSafetyTest =
    init.then(interrupt).then(recoverDraft(true)).then(replaceDraft).then(removeOpenedDraft(false))
      .expect(s.removed == Foreign and not(Safety))
}
