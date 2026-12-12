module PyPIDraftIdentity {
  type Entry = Missing | Approved | OtherDirectory | DirectoryLink
  type Phase = Idle | Ready | Checked | Installed | Done
  type State = { phase: Phase, draft: Entry, output: Entry, contender: Entry,
    sourceChecked: bool, accepted: bool }

  var s: State
  pure val replacements = Set(OtherDirectory, DirectoryLink)

  action init = s' = { phase: Idle, draft: Missing, output: Missing, contender: Missing,
    sourceChecked: false, accepted: false }

  action createDraft = all {
    s.phase.in(Set(Idle, Done)) and s.output == Missing and s.draft == Missing,
    s' = { ...s, phase: Ready, draft: Approved, sourceChecked: false, accepted: false },
  }

  action replaceDraft(entry: Entry): bool = all {
    s.phase.in(Set(Ready, Checked)) and entry.in(replacements),
    s' = { ...s, draft: entry },
  }

  action inspectSource(check: bool): bool = all {
    s.phase == Ready,
    s' = { ...s, phase: if (not(check) or s.draft == Approved) Checked else Done,
      sourceChecked: s.draft == Approved },
  }

  action contend = all {
    s.phase != Installed and s.output == Missing,
    s' = { ...s, output: OtherDirectory, contender: OtherDirectory },
  }

  action renameExclusive = all {
    s.phase == Checked,
    s' = if (s.output == Missing) { ...s, phase: Installed, output: s.draft, draft: Missing }
      else { ...s, phase: Done, draft: if (s.draft == Approved) Missing else s.draft },
  }

  action replaceInstalled(entry: Entry): bool = all {
    s.phase == Installed and entry.in(replacements),
    s' = { ...s, output: entry },
  }

  action inspectOutput(check: bool): bool = all {
    s.phase == Installed,
    s' = { ...s, phase: Done, accepted: not(check) or s.output == Approved },
  }

  // Recovery cannot discard a path that differs from the persisted receipt.
  // The owner of the other directory can move it away to unblock preparation.
  action externalRemoval = all {
    s.phase == Done and (s.draft.in(replacements) or s.output.in(replacements)),
    s' = { ...s, draft: if (s.draft.in(replacements)) Missing else s.draft,
      output: if (s.output.in(replacements)) Missing else s.output,
      contender: Missing },
  }

  action step = {
    nondet entry = replacements.oneOf()
    any { createDraft, replaceDraft(entry), inspectSource(true), contend,
      renameExclusive, replaceInstalled(entry), inspectOutput(true), externalRemoval, s' = s }
  }

  action replacedSource(check: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => if (s.draft == Approved) replaceDraft(OtherDirectory) else inspectSource(check)
    | Checked => renameExclusive
    | Installed => inspectOutput(true)
    | Done => s' = s
  }

  action replacedOutput(check: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => inspectSource(true)
    | Checked => renameExclusive
    | Installed => if (s.output == Approved) replaceInstalled(DirectoryLink) else inspectOutput(check)
    | Done => s' = s
  }

  action replacedSourceStep = replacedSource(true)
  action replacedOutputStep = replacedOutput(true)
  action trustsReplacementSourceStep = replacedSource(false)
  action trustsRenameReceiptStep = replacedOutput(false)

  val Safety = all {
    s.phase.in(Set(Checked, Installed)) implies s.sourceChecked,
    s.accepted implies s.phase == Done and s.sourceChecked and s.output == Approved and s.draft == Missing,
    s.contender != Missing implies s.output == s.contender,
    (s.phase == Done and s.draft.in(replacements)) implies not(s.accepted),
  }
}
