module CgroupCloseAccountingSpec {
  const STOP_ON_FAULT: bool
  type Sample = Unchanged | Memory | Processes | Unreadable
  type Stage = Fresh | FirstRead | Finished
  type Root = { active: bool, sample: Sample }
  type Evidence = { first: Root, later: Root }
  type State = { stage: Stage, evidence: Evidence, firstRecorded: Sample, laterRecorded: Sample, failed: bool }
  var s: State

  pure val memory = { active: true, sample: Memory }
  pure val fault = { active: true, sample: Unreadable }
  pure val standard = { first: fault, later: memory }
  pure def record(root: Root): Sample = if (root.active and root.sample != Unreadable) root.sample else Unchanged
  pure def fails(root: Root): bool = root.active and root.sample == Unreadable

  action init = s' = { stage: Fresh, evidence: standard, firstRecorded: Unchanged,
    laterRecorded: Unchanged, failed: false }
  action first(evidence: Evidence): bool = all {
    s.stage == Fresh,
    s' = { ...s, stage: FirstRead, evidence: evidence, firstRecorded: record(evidence.first),
      failed: fails(evidence.first) },
  }
  action later = all {
    s.stage == FirstRead,
    s' = { ...s, stage: Finished,
      laterRecorded: if (STOP_ON_FAULT and s.failed) Unchanged else record(s.evidence.later),
      failed: s.failed or fails(s.evidence.later) },
  }

  action faultBeforeMemoryStep = any { first(standard), later }
  action processesBeforeFaultStep = any { first({ first: { ...memory, sample: Processes }, later: fault }), later }
  action inactiveFaultStep = any { first({ ...standard, first: { ...fault, active: false } }), later }
  action step = any {
    all {
      nondet firstActive = Bool.oneOf()
      nondet laterActive = Bool.oneOf()
      nondet firstSample = Set(Unchanged, Memory, Processes, Unreadable).oneOf()
      nondet laterSample = Set(Unchanged, Memory, Processes, Unreadable).oneOf()
      first({ first: { active: firstActive, sample: firstSample }, later: { active: laterActive, sample: laterSample } }),
    },
    later,
  }

  val Safety = s.stage != Finished or all {
    s.firstRecorded == record(s.evidence.first),
    s.laterRecorded == record(s.evidence.later),
    s.failed == (fails(s.evidence.first) or fails(s.evidence.later)),
  }
}

module CgroupCloseAccounting { import CgroupCloseAccountingSpec(STOP_ON_FAULT=false).* }
module CgroupCloseAccountingStopsOnFault { import CgroupCloseAccountingSpec(STOP_ON_FAULT=true).* }
