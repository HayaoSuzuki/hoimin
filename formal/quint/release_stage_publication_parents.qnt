module ReleaseStagePublicationParents {
  type Parent = Opened | Replacement | Unused
  type Draft = Approved | Foreign | Absent
  type Phase = Ready | Renamed | Finished
  type State = { phase: Phase, stageAtPath: Parent, outputParentAtPath: Parent,
    draftInOpenedStage: Draft, occupiedAtOpenedDestination: bool,
    movedFrom: Parent, movedTo: Parent, movedDraft: Draft, accepted: bool }

  var s: State

  // The attempt has opened both parent directories and checked the source name.
  action init = s' = { phase: Ready, stageAtPath: Opened, outputParentAtPath: Opened,
    draftInOpenedStage: Approved, occupiedAtOpenedDestination: false,
    movedFrom: Unused, movedTo: Unused, movedDraft: Absent, accepted: false }

  action replaceStage = all {
    s.phase == Ready and s.stageAtPath == Opened,
    s' = { ...s, stageAtPath: Replacement },
  }

  action replaceOutputParent = all {
    s.phase == Ready and s.outputParentAtPath == Opened,
    s' = { ...s, stageAtPath: Replacement, outputParentAtPath: Replacement },
  }

  action replaceDraftInOpenedStage = all {
    s.phase == Ready and s.draftInOpenedStage == Approved,
    s' = { ...s, draftInOpenedStage: Foreign },
  }

  action occupyOpenedDestination = all {
    s.phase == Ready and not(s.occupiedAtOpenedDestination),
    s' = { ...s, occupiedAtOpenedDestination: true },
  }

  action publish(useStage: bool, useParent: bool): bool = {
    val source = if (useStage) Opened else s.stageAtPath
    val destination = if (useParent) Opened else s.outputParentAtPath
    all {
      s.phase == Ready,
      s' = if (destination == Opened and s.occupiedAtOpenedDestination)
        { ...s, phase: Finished }
      else { ...s, phase: Renamed, movedFrom: source, movedTo: destination,
        movedDraft: if (source == Opened) s.draftInOpenedStage else Foreign },
    }
  }

  action verifyAndReclaim = all {
    s.phase == Renamed,
    s' = { ...s, phase: Finished,
      accepted: s.movedDraft == Approved and s.movedTo == Opened and
        s.outputParentAtPath == Opened and s.stageAtPath == Opened },
  }

  action stopped = all { s.phase == Finished, s' = s }

  action step = any {
    replaceStage, replaceOutputParent, replaceDraftInOpenedStage, occupyOpenedDestination,
    publish(true, true), verifyAndReclaim, stopped,
  }

  action parentSwap(useParents: bool): bool = match s.phase {
    | Ready => if (s.outputParentAtPath == Opened) replaceOutputParent
      else publish(useParents, useParents)
    | Renamed => verifyAndReclaim
    | Finished => stopped
  }

  action preservesPrivateDraftStep = parentSwap(true)
  action reopensRenameParentsStep = parentSwap(false)

  val Safety = all {
    s.movedFrom != Replacement,
    s.movedTo != Replacement,
    s.occupiedAtOpenedDestination implies s.movedTo != Opened,
    s.accepted implies s.movedDraft == Approved and s.outputParentAtPath == Opened,
  }
}
