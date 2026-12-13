module PyPIDraftIdentity {
  type Entry = Missing | Approved | OtherDirectory | DirectoryLink
  type Phase = Idle | Ready | Checked | Installed | Done
  type State = { phase: Phase, draft: Entry, output: Entry, contender: Entry,
    sourceChecked: bool, accepted: bool, peerWritten: bool, peerDiscarded: bool,
    payloadMatches: bool }

  var s: State
  pure val replacements = Set(OtherDirectory, DirectoryLink)

  action init = s' = { phase: Idle, draft: Missing, output: Missing, contender: Missing,
    sourceChecked: false, accepted: false, peerWritten: false, peerDiscarded: false,
    payloadMatches: true }

  action createDraft = all {
    s.phase.in(Set(Idle, Done)) and s.output == Missing and s.draft == Missing,
    s' = { ...s, phase: Ready, draft: Approved, sourceChecked: false, accepted: false,
      payloadMatches: true },
  }

  action replaceDraft(entry: Entry): bool = all {
    s.phase.in(Set(Ready, Checked)) and entry.in(replacements),
    s' = { ...s, draft: entry },
  }

  action childCreateAfterParentSwap(relative: bool): bool = all {
    s.phase == Ready and s.draft == Approved,
    s' = { ...s, draft: DirectoryLink, peerWritten: s.peerWritten or not(relative) },
  }

  action createUsingReceipt(useClaim: bool): bool = all {
    s.phase == Ready and s.draft == OtherDirectory,
    val expected = if (useClaim) Approved else s.draft
    s' = { ...s, phase: Done, peerWritten: s.peerWritten or s.draft == expected },
  }

  action discardUsingReceipt(useClaim: bool): bool = all {
    s.phase == Done and s.draft == OtherDirectory,
    val expected = if (useClaim) Approved else s.draft
    val discard = s.draft == expected
    s' = { ...s, draft: if (discard) Missing else s.draft,
      peerDiscarded: s.peerDiscarded or discard },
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

  action changePayload = all {
    s.phase.in(Set(Checked, Installed)) and s.payloadMatches,
    s' = { ...s, payloadMatches: false },
  }

  action inspectOutput(checkIdentity: bool, checkBytes: bool): bool = all {
    s.phase == Installed,
    s' = { ...s, phase: Done, accepted: (not(checkIdentity) or s.output == Approved)
      and (not(checkBytes) or s.payloadMatches) },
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
    any { createDraft, replaceDraft(entry), childCreateAfterParentSwap(true), inspectSource(true),
      createUsingReceipt(true), discardUsingReceipt(true),
      contend, renameExclusive, replaceInstalled(entry), changePayload, inspectOutput(true, true),
      externalRemoval, s' = s }
  }

  action replacedSource(check: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => if (s.draft == Approved) replaceDraft(OtherDirectory) else inspectSource(check)
    | Checked => renameExclusive
    | Installed => inspectOutput(true, true)
    | Done => s' = s
  }

  action replacedOutput(check: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => inspectSource(true)
    | Checked => renameExclusive
    | Installed => if (s.output == Approved) replaceInstalled(DirectoryLink) else inspectOutput(check, true)
    | Done => s' = s
  }

  action replacedSourceStep = replacedSource(true)
  action replacedOutputStep = replacedOutput(true)
  action trustsReplacementSourceStep = replacedSource(false)
  action trustsRenameReceiptStep = replacedOutput(false)

  action swappedParent(relative: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => if (s.draft == Approved) childCreateAfterParentSwap(relative) else inspectSource(true)
    | _ => s' = s
  }

  action changedBytes(check: bool): bool = match s.phase {
    | Idle => createDraft
    | Ready => inspectSource(true)
    | Checked => if (s.payloadMatches) changePayload else renameExclusive
    | Installed => inspectOutput(true, check)
    | Done => s' = s
  }

  action relativeCreationStep = swappedParent(true)
  action reopensDraftParentStep = swappedParent(false)
  action changedBytesStep = changedBytes(true)
  action skipsPublishedByteCheckStep = changedBytes(false)

  action refusesReplacementReceiptStep = match s.phase {
    | Idle => createDraft
    | Ready => if (s.draft == Approved) replaceDraft(OtherDirectory) else createUsingReceipt(true)
    | Done => if (s.draft == OtherDirectory) discardUsingReceipt(true) else s' = s
    | _ => s' = s
  }

  val Safety = all {
    s.phase.in(Set(Checked, Installed)) implies s.sourceChecked,
    s.accepted implies s.phase == Done and s.sourceChecked and s.output == Approved
      and s.draft == Missing and s.payloadMatches,
    not(s.peerWritten),
    not(s.peerDiscarded),
    s.contender != Missing implies s.output == s.contender,
    (s.phase == Done and s.draft.in(replacements)) implies not(s.accepted),
  }
}
