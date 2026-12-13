module ReleaseAssemblyOwnership {
  type Directory = Missing | Owned | Foreign
  type Phase = OpeningCopy | WritingCopy | OpeningValidation | Validating
    | Prepared | Renaming | Confirming | Recovering | Removing | Finished
  type State = { phase: Phase, draft: Directory, output: Directory,
    openedDraft: Directory, copiedTo: Directory, validatedFrom: Directory,
    reported: bool, removed: Directory }

  var s: State

  action init = s' = {
    phase: OpeningCopy, draft: Owned, output: Missing, openedDraft: Missing, copiedTo: Missing,
    validatedFrom: Missing, reported: false, removed: Missing,
  }

  action replaceDraft = all {
    s.phase.in(Set(OpeningCopy, WritingCopy, OpeningValidation, Validating,
      Prepared, Renaming, Recovering, Removing)) and s.draft == Owned,
    s' = { ...s, draft: Foreign },
  }

  action openCopyDirectory = all {
    s.phase == OpeningCopy,
    s' = if (s.draft == Owned) { ...s, phase: WritingCopy, openedDraft: s.draft }
      else { ...s, phase: Recovering },
  }

  action copyChild(useHandle: bool): bool = all {
    s.phase == WritingCopy,
    s' = { ...s, phase: OpeningValidation, copiedTo: if (useHandle) s.openedDraft else s.draft },
  }

  action openValidationDirectory = all {
    s.phase == OpeningValidation,
    s' = if (s.draft == Owned) { ...s, phase: Validating, openedDraft: s.draft }
      else { ...s, phase: Recovering },
  }

  action validateAssets(useHandle: bool): bool = all {
    s.phase == Validating,
    s' = { ...s, phase: Prepared, validatedFrom: if (useHandle) s.openedDraft else s.draft },
  }

  action restoreDraft = all {
    s.phase.in(Set(Validating, Prepared)) and s.draft == Foreign,
    s' = { ...s, draft: Owned },
  }

  action checkDraft = all {
    s.phase == Prepared,
    s' = { ...s, phase: if (s.draft == Owned) Renaming else Recovering },
  }

  action renameDraft = all {
    s.phase == Renaming,
    s' = { ...s, phase: Confirming, output: s.draft, draft: Missing },
  }

  action replaceOutput = all {
    s.phase == Confirming and s.output == Owned,
    s' = { ...s, output: Foreign },
  }

  action confirmOutput(bindIdentity: bool): bool = all {
    s.phase == Confirming,
    s' = { ...s, phase: Recovering, reported: not(bindIdentity) or s.output == Owned },
  }

  action interrupt = all {
    s.phase.in(Set(OpeningCopy, WritingCopy, OpeningValidation, Validating, Prepared,
      Renaming, Confirming)),
    s' = { ...s, phase: Recovering },
  }

  action recoverDraft(bindIdentity: bool): bool = all {
    s.phase == Recovering,
    s' = if (s.draft == Owned) { ...s, phase: Removing, openedDraft: s.draft }
      else if (bindIdentity) { ...s, phase: Finished }
      else { ...s, phase: Finished, draft: Missing, removed: s.draft },
  }

  action removeOpenedDraft(useHandle: bool): bool = all {
    s.phase == Removing,
    val target = if (useHandle) s.openedDraft else s.draft
    s' = { ...s, phase: Finished, draft: if (s.draft == target) Missing else s.draft,
      removed: target },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceDraft, openCopyDirectory, copyChild(true), openValidationDirectory,
    validateAssets(true), restoreDraft, checkDraft, renameDraft, replaceOutput, confirmOutput(true),
    interrupt, recoverDraft(true), removeOpenedDraft(true), stopped,
  }

  action replacementWith(bindIdentity: bool): bool = match s.phase {
    | OpeningCopy => openCopyDirectory
    | WritingCopy => copyChild(true)
    | OpeningValidation => openValidationDirectory
    | Validating => validateAssets(true)
    | Prepared => checkDraft
    | Renaming => renameDraft
    | Confirming => if (s.output == Owned) replaceOutput else confirmOutput(bindIdentity)
    | Recovering => recoverDraft(true)
    | Removing => removeOpenedDraft(true)
    | Finished => stopped
  }

  action detectsReplacedOutputStep = replacementWith(true)
  action trustsRenameAloneStep = replacementWith(false)

  action copyAfterDraftMovesStep = match s.phase {
    | OpeningCopy => openCopyDirectory
    | WritingCopy => if (s.draft == Owned) replaceDraft else copyChild(true)
    | OpeningValidation => openValidationDirectory
    | Prepared => checkDraft
    | Recovering => recoverDraft(true)
    | Removing => removeOpenedDraft(true)
    | Finished => stopped
    | _ => interrupt
  }

  action cleanupAfterDraftMovesStep = match s.phase {
    | OpeningCopy => interrupt
    | Recovering => recoverDraft(true)
    | Removing => if (s.draft == Owned) replaceDraft else removeOpenedDraft(true)
    | _ => stopped
  }

  val Safety = all {
    s.copiedTo != Foreign,
    s.validatedFrom != Foreign,
    s.reported implies (s.output == Owned and s.validatedFrom == Owned),
    s.removed != Foreign,
  }
}
