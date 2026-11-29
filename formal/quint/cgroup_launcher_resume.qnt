module CgroupLauncherResumeSpec {
  const RESUME_BY_NUMBER: bool
  type Stage = New | Bound | Assigned | Finished
  type Identity = Launcher | Replacement | Nobody
  type Input = { captured: bool, stoppedAtAssignment: bool, stoppedAtResume: bool, descriptorWorks: bool }
  type State = { stage: Stage, input: Input, captured: Identity, current: Identity,
    wroteMembership: bool, rechecked: bool, resumed: Identity, failed: bool }
  var s: State

  pure val normal = { captured: true, stoppedAtAssignment: true, stoppedAtResume: true, descriptorWorks: true }
  action init = s' = { stage: New, input: normal, captured: Nobody, current: Launcher,
    wroteMembership: false, rechecked: false, resumed: Nobody, failed: false }
  action bind(input: Input): bool = all {
    s.stage == New,
    s' = { ...s, input: input, stage: Bound, captured: if (input.captured) Launcher else Nobody },
  }
  action attachMember = all {
    s.stage == Bound,
    s' = if (s.input.stoppedAtAssignment) { ...s, stage: Assigned, wroteMembership: true }
      else { ...s, stage: Finished, failed: true },
  }
  action reuse = all {
    s.stage == Assigned, s.current == Launcher,
    s' = { ...s, current: Replacement },
  }
  action resume = all {
    s.stage == Assigned,
    val byNumber = RESUME_BY_NUMBER or s.captured == Nobody
    val checked = not(byNumber) or (s.input.stoppedAtResume and s.current == Launcher)
    val works = byNumber or s.input.descriptorWorks
    s' = { ...s, stage: Finished, rechecked: byNumber and not(RESUME_BY_NUMBER),
      resumed: if ((checked or RESUME_BY_NUMBER) and works)
        (if (byNumber) s.current else s.captured) else Nobody,
      failed: not((checked or RESUME_BY_NUMBER) and works) },
  }

  action scenario(input: Input, reused: bool): bool = match s.stage {
    | New => bind(input)
    | Bound => attachMember
    | Assigned => if (reused and s.current == Launcher) reuse else resume
    | Finished => all { s.stage == New, s' = s }
  }
  action pinnedStep = scenario(normal, true)
  action pinnedFailureStep = scenario({ ...normal, descriptorWorks: false }, true)
  action noDescriptorLostStep = scenario({ ...normal, captured: false, stoppedAtResume: false }, true)
  action noDescriptorStoppedStep = scenario({ ...normal, captured: false }, false)
  action lostBeforeAssignmentStep = scenario({ ...normal, stoppedAtAssignment: false }, false)
  action step = any {
    nondet captured = Bool.oneOf()
    nondet beforeAssign = Bool.oneOf()
    nondet beforeResume = Bool.oneOf()
    nondet descriptorWorks = Bool.oneOf()
    bind({ captured: captured, stoppedAtAssignment: beforeAssign,
      stoppedAtResume: beforeResume, descriptorWorks: descriptorWorks }),
    attachMember, reuse, resume,
  }

  val Safety = all {
    s.resumed != Nobody implies (s.resumed == Launcher and s.wroteMembership),
    (s.resumed != Nobody and s.captured == Nobody) implies s.rechecked,
    (s.stage == Finished and not(s.input.stoppedAtAssignment)) implies not(s.wroteMembership),
    (s.stage == Finished and s.captured != Nobody and not(s.input.descriptorWorks)) implies
      (not(s.rechecked) and s.resumed == Nobody),
  }
}

module CgroupLauncherResume { import CgroupLauncherResumeSpec(RESUME_BY_NUMBER=false).* }
module CgroupLauncherResumeUsesNumber { import CgroupLauncherResumeSpec(RESUME_BY_NUMBER=true).* }
