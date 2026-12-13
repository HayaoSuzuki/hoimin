// Wheel staging starts after archive installation. Callers share one lock
// and every retry completes without another process exit.
module ReleaseWheelRecovery {
  type Phase = Idle | Copying | Partial | Ready | Installed | Stopped | Done
  type Published = Prior | First | Rebuilt
  type Stage = Absent | Marked | PartialDraft | CompleteDraft
  type Selection = Initial | Rebuild | Dropped
  type State = { phase: Phase, published: Published, firstExit: Published,
    stage: Stage, selection: Selection }

  var s: State

  action init = s' = { phase: Idle, published: Prior, firstExit: Prior,
    stage: Absent, selection: Initial }

  action begin = all {
    s.phase == Idle,
    s' = { ...s, phase: Copying, stage: Marked },
  }

  action startCopy = all {
    s.phase == Copying,
    s' = { ...s, phase: Partial, stage: PartialDraft },
  }

  action finishCopy = all {
    s.phase == Partial,
    s' = { ...s, phase: Ready, stage: CompleteDraft },
  }

  val installedBytes = if (s.selection == Initial) First else Rebuilt

  action replace = all {
    s.phase == Ready,
    s' = { ...s, phase: Installed, stage: Marked, published: installedBytes },
  }

  action clean = all {
    s.phase == Installed,
    s' = { ...s, phase: Done, stage: Absent },
  }

  action interrupt = all {
    s.phase.in(Set(Partial, Ready, Installed)),
    s.selection == Initial,
    s' = { ...s, phase: Stopped, firstExit: s.published },
  }

  action retry(selected: bool, reclaim: bool): bool = all {
    s.phase == Stopped,
    s' = if (selected) { ...s, phase: Copying, selection: Rebuild, stage: Marked }
      else { ...s, phase: Done, selection: Dropped, stage: if (reclaim) Absent else s.stage },
  }

  action advance = match s.phase {
    | Idle => begin
    | Copying => startCopy
    | Partial => finishCopy
    | Ready => replace
    | Installed => clean
    | _ => s' = s
  }

  action step = if (s.phase == Stopped) {
    nondet selected = Bool.oneOf()
    retry(selected, true)
  } else any { advance, interrupt }

  action recoveryStep(cut: Phase, selected: bool): bool =
    if (s.phase == Stopped) retry(selected, true)
    else if (s.phase == cut and s.selection == Initial) interrupt
    else advance

  action duringCopyDroppedStep = recoveryStep(Partial, false)
  action afterReplaceRebuiltStep = recoveryStep(Installed, true)
  action skipsReclaimStep = if (s.phase == Stopped) retry(false, false) else duringCopyDroppedStep

  val inventoryClean = s.stage == Absent
  val Safety = all {
    (s.phase == Copying or s.phase == Installed) implies s.stage == Marked,
    (s.phase == Partial) implies s.stage == PartialDraft,
    (s.phase == Ready) implies s.stage == CompleteDraft,
    s.phase.in(Set(Copying, Partial, Ready)) implies
      s.published == (if (s.selection == Initial) Prior else s.firstExit),
    (s.phase == Installed) implies s.published == installedBytes,
    (s.phase == Done) implies inventoryClean and
      s.published == (if (s.selection == Dropped) s.firstExit else installedBytes),
  }
}
