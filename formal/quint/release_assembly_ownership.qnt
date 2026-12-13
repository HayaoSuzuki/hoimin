module ReleaseAssemblyOwnership {
  type Directory = Missing | Owned | Foreign
  type Phase = Prepared | Renaming | Confirming | Recovering | Finished
  type State = { phase: Phase, draft: Directory, output: Directory,
    reported: bool, removedForeign: bool }

  var s: State

  action init = s' = {
    phase: Prepared, draft: Owned, output: Missing, reported: false, removedForeign: false,
  }

  action replaceDraft = all {
    s.phase.in(Set(Prepared, Renaming, Recovering)) and s.draft == Owned,
    s' = { ...s, draft: Foreign },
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
    s.phase.in(Set(Prepared, Renaming, Confirming)),
    s' = { ...s, phase: Recovering },
  }

  action recoverDraft(bindIdentity: bool): bool = all {
    s.phase == Recovering,
    val remove = not(bindIdentity) or s.draft == Owned
    s' = { ...s, phase: Finished, draft: if (remove) Missing else s.draft,
      removedForeign: remove and s.draft == Foreign },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceDraft, checkDraft, renameDraft, replaceOutput, confirmOutput(true),
    interrupt, recoverDraft(true), stopped,
  }

  action replacementWith(bindIdentity: bool): bool = match s.phase {
    | Prepared => checkDraft
    | Renaming => renameDraft
    | Confirming => if (s.output == Owned) replaceOutput else confirmOutput(bindIdentity)
    | Recovering => recoverDraft(true)
    | Finished => stopped
  }

  action detectsReplacedOutputStep = replacementWith(true)
  action trustsRenameAloneStep = replacementWith(false)

  val Safety = all {
    s.reported implies s.output == Owned,
    not(s.removedForeign),
  }
}
