module ReleaseAssemblyOwnershipTest {
  import ReleaseAssemblyOwnership.* from "./release_assembly_ownership"

  run unchangedDraftPublishesTest =
    init.then(checkDraft).then(renameDraft).then(confirmOutput(true)).then(recoverDraft(true))
      .expect(s.reported and s.output == Owned and Safety)

  run changedDraftIsPreservedTest =
    init.then(replaceDraft).then(checkDraft).then(recoverDraft(true))
      .expect(not(s.reported) and s.draft == Foreign and Safety)

  run changeBetweenPrecheckAndRenameIsDetectedTest =
    init.then(checkDraft).then(replaceDraft).then(renameDraft).then(confirmOutput(true))
      .expect(not(s.reported) and s.output == Foreign and Safety)

  run changeAfterRenameIsDetectedTest =
    init.then(checkDraft).then(renameDraft).then(replaceOutput).then(confirmOutput(true))
      .expect(not(s.reported) and s.output == Foreign and Safety)

  run trustingRenameViolatesSafetyTest =
    init.then(checkDraft).then(renameDraft).then(replaceOutput).then(confirmOutput(false))
      .expect(s.reported and not(Safety))

  run reclaimingUnownedDraftViolatesSafetyTest =
    init.then(interrupt).then(replaceDraft).then(recoverDraft(false))
      .expect(s.removedForeign and not(Safety))
}
