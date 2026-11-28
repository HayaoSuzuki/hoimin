module CandidateSpoolCapacity {
  type Phase = Initial | Ready | FirstWritten | Finished | Stopped
  type Outcome = Untried | Written | OwnedLimit | FilesystemReserve | SequenceMismatch
  type Input = { maxOwned: int, outside: int, free: int, minFree: int, second: int }
  type Spool = { phase: Phase, input: Input, committed: int, length: int,
    outcome: Outcome, published: bool }
  var s: Spool

  pure val recordBytes = 513

  action init = s' = { phase: Initial,
    input: { maxOwned: 1, outside: 0, free: 1, minFree: 1, second: 2 },
    committed: 0, length: 0, outcome: Untried, published: false }

  action appendRecord(sequence: int, writeBeforeAdmission: bool): bool = {
    val nextLength = s.length + recordBytes
    val outcome = if (sequence != s.committed + 1) SequenceMismatch
      else if (s.input.outside + nextLength >= s.input.maxOwned) OwnedLimit
      else if (s.input.free - nextLength <= s.input.minFree) FilesystemReserve
      else Written
    val success = outcome == Written
    val finish = success and s.phase == FirstWritten
    s' = { ...s, outcome: outcome, published: finish,
      phase: if (finish) Finished else if (success) FirstWritten else Stopped,
      committed: s.committed + (if (success) 1 else 0),
      length: if (success or writeBeforeAdmission) nextLength else s.length }
  }

  action scenario(input: Input, writeBeforeAdmission: bool): bool = match s.phase {
    | Initial => s' = { ...s, phase: Ready, input: input }
    | Ready => appendRecord(1, writeBeforeAdmission)
    | FirstWritten => appendRecord(s.input.second, writeBeforeAdmission)
    | _ => all { s.phase == Initial, s' = s }
  }

  pure val normal = { maxOwned: 1500, outside: 100, free: 2000, minFree: 1, second: 2 }
  action fitsStep = scenario(normal, false)
  action ownedBoundaryStep = scenario({ ...normal, maxOwned: 1126 }, false)
  action firstRecordBoundaryStep = scenario({ ...normal, maxOwned: 613 }, false)
  action filesystemBoundaryStep = scenario({ ...normal, free: 514 }, false)
  action invalidSequenceStep = scenario({ ...normal, second: 3 }, false)
  action writeBeforeAdmissionStep = scenario({ ...normal, maxOwned: 1126 }, true)

  action step = any { fitsStep, ownedBoundaryStep, firstRecordBoundaryStep,
    filesystemBoundaryStep, invalidSequenceStep }

  val Safety = all {
    s.length == s.committed * recordBytes,
    s.input.outside + s.length < s.input.maxOwned,
    s.committed > 0 implies s.input.free - s.length > s.input.minFree,
    s.published implies (s.phase == Finished and s.committed == 2),
    s.phase == Stopped implies not(s.published),
  }
}
