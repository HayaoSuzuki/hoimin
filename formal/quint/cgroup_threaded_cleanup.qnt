module CgroupThreadedCleanupSpec {
  const REQUIRE_DIRECT_MEMBERSHIP: bool
  type Scan = Readable | ThreadedDescendant | ThreadedRoot | UnreadableMembership
  type Population = NoLiveProcesses | LiveProcesses | UnreadablePopulation
  type Outcome = Pending | Complete | Retry | MemberError | PopulationError
  type Evidence = { kernelKill: bool, scan: Scan, population: Population }
  type State = { evidence: Evidence, outcome: Outcome }
  var s: State

  pure val empty = { kernelKill: true, scan: ThreadedDescendant, population: NoLiveProcesses }
  action init = s' = { evidence: empty, outcome: Pending }

  action observe(evidence: Evidence): bool = all {
    s.outcome == Pending,
    val blocked = not(evidence.kernelKill) and
      (evidence.scan == ThreadedRoot or evidence.scan == UnreadableMembership)
    val directReadFails = REQUIRE_DIRECT_MEMBERSHIP and evidence.scan == ThreadedDescendant
    val outcome = if (blocked or directReadFails) MemberError else match evidence.population {
      | NoLiveProcesses => Complete
      | LiveProcesses => Retry
      | UnreadablePopulation => PopulationError
    }
    s' = { evidence: evidence, outcome: outcome },
  }

  action kernelStep = observe(empty)
  action fallbackStep = observe({ ...empty, kernelKill: false })
  action threadedRootStep = observe({ ...empty, kernelKill: false, scan: ThreadedRoot })
  action populatedStep = observe({ ...empty, population: LiveProcesses })
  action unreadableStep = observe({ ...empty, population: UnreadablePopulation })

  action step = all {
    nondet kernelKill = Bool.oneOf()
    nondet scan = Set(Readable, ThreadedDescendant, ThreadedRoot, UnreadableMembership).oneOf()
    nondet population = Set(NoLiveProcesses, LiveProcesses, UnreadablePopulation).oneOf()
    observe({ kernelKill: kernelKill, scan: scan, population: population }),
  }

  val Safety = s.outcome == Pending or all {
    s.outcome == Complete implies s.evidence.population == NoLiveProcesses,
    (s.evidence.population == NoLiveProcesses and
      (s.evidence.kernelKill or s.evidence.scan == ThreadedDescendant)) implies s.outcome == Complete,
    (not(s.evidence.kernelKill) and s.evidence.scan == ThreadedRoot) implies s.outcome == MemberError,
    (s.evidence.kernelKill and s.evidence.population == LiveProcesses) implies s.outcome == Retry,
  }
}

module CgroupThreadedCleanup { import CgroupThreadedCleanupSpec(REQUIRE_DIRECT_MEMBERSHIP=false).* }
module CgroupThreadedCleanupReadsEveryMember { import CgroupThreadedCleanupSpec(REQUIRE_DIRECT_MEMBERSHIP=true).* }
