module CgroupDelegatedParentSpec {
  const ACCEPT_DISTANT_ANCESTOR: bool
  type Relation = CurrentGroup | DirectParent | DistantAncestor | Unrelated
  type Choice = Current | Delegated | Rejected
  type Evidence = { explicit: bool, relation: Relation, memberVerified: bool, inMount: bool }
  type State = { selected: bool, evidence: Evidence, choice: Choice }
  var s: State

  pure val direct = { explicit: true, relation: DirectParent, memberVerified: true, inMount: true }
  action init = s' = { selected: false, evidence: direct, choice: Rejected }

  action selectParent(evidence: Evidence): bool = all {
    not(s.selected),
    val permitted = evidence.inMount and (evidence.relation == DirectParent or
      (ACCEPT_DISTANT_ANCESTOR and evidence.relation == DistantAncestor))
    val choice = if (not(evidence.memberVerified)) Rejected else
      (if (evidence.explicit) (if (permitted) Delegated else Rejected) else Current)
    s' = { selected: true, evidence: evidence, choice: choice },
  }

  action defaultStep = selectParent({ ...direct, explicit: false })
  action directStep = selectParent(direct)
  action distantStep = selectParent({ ...direct, relation: DistantAncestor })
  action outsideMountStep = selectParent({ ...direct, inMount: false })

  action step = all {
    nondet explicit = Bool.oneOf()
    nondet relation = Set(CurrentGroup, DirectParent, DistantAncestor, Unrelated).oneOf()
    nondet memberVerified = Bool.oneOf()
    nondet inMount = Bool.oneOf()
    selectParent({ explicit: explicit, relation: relation, memberVerified: memberVerified, inMount: inMount }),
  }

  val Safety = not(s.selected) or all {
    s.choice == Delegated implies (s.evidence.explicit and s.evidence.relation == DirectParent and
      s.evidence.memberVerified and s.evidence.inMount),
    s.choice == Current implies (s.evidence.memberVerified and not(s.evidence.explicit)),
  }
}

module CgroupDelegatedParent { import CgroupDelegatedParentSpec(ACCEPT_DISTANT_ANCESTOR=false).* }
module CgroupDelegatedParentChoosesDistant { import CgroupDelegatedParentSpec(ACCEPT_DISTANT_ANCESTOR=true).* }
