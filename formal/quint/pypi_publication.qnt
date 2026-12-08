// Publication of one immutable release by overlapping dispatches. Each index
// has its own upload concurrency group. Verification jobs use separate steps.
module PyPIPublication {
  type Index = TestPyPI | Production
  type Observation = Unobserved | MetadataAbsent | ExistingVerified | Invalid
  type Reply = Acknowledged | Refused | CommittedWithoutReply | Unresolved
  type Phase = Dormant | Inspecting | Inspected | Queued | Publishing | AwaitingVerify |
    Done | Failed | Cancelled
  type Failure = NoFailure | InspectFailed | Duplicate | UploadFailed | VerificationFailed
  type Run = {
    index: Index, phase: Phase, observation: Observation, failure: Failure,
    nextWheel: int, productionRequested: bool, testVerified: bool,
  }
  type Submission = { job: int, wheel: int }
  type Group = { running: int, pending: int, files: Set[int], unresolved: Set[Submission] }
  type State = { runs: int -> Run, groups: Index -> Group }

  var s: State

  pure val jobs = Set(1, 2, 3)
  pure val indexes = Set(TestPyPI, Production)
  pure val wheels = Set(1, 2, 3)
  pure val idle: Run = { index: TestPyPI, phase: Dormant, observation: Unobserved,
    failure: NoFailure, nextWheel: 1, productionRequested: false, testVerified: false }

  action init = s' = { runs: jobs.mapBy(_ => idle), groups: indexes.mapBy(_ =>
    { running: 0, pending: 0, files: Set(), unresolved: Set() }) }

  action start(job: int, productionRequested: bool): bool = all {
    s.runs.get(job).phase == Dormant,
    s' = { ...s, runs: s.runs.put(job, { ...idle, phase: Inspecting,
      productionRequested: productionRequested }) },
  }

  action inspect(job: int, observation: Observation): bool = {
    val jobState = s.runs.get(job)
    all {
      jobState.phase == Inspecting and observation != Unobserved,
      // A successful observation includes exact inventory, bytes and provenance.
      observation != ExistingVerified or s.groups.get(jobState.index).files == wheels,
      s' = { ...s, runs: s.runs.put(job,
        if (observation == Invalid) { ...jobState, phase: Failed, failure: InspectFailed }
        else { ...jobState, phase: Inspected, observation: observation }) },
    }
  }

  action queue(job: int): bool = {
    val jobState = s.runs.get(job)
    val group = s.groups.get(jobState.index)
    val queued = s.runs.put(job, { ...jobState, phase: Queued })
    val replaced = if (group.pending == 0) queued
      else queued.put(group.pending, { ...queued.get(group.pending), phase: Cancelled })
    all {
      jobState.phase == Inspected,
      s' = { ...s, runs: replaced,
        groups: s.groups.put(jobState.index, { ...group, pending: job }) },
    }
  }

  action acquire(index: Index): bool = {
    val group = s.groups.get(index)
    val job = group.pending
    all {
      group.running == 0 and job != 0,
      s' = { ...s, runs: s.runs.put(job, { ...s.runs.get(job), phase: Publishing }),
        groups: s.groups.put(index, { ...group, running: job, pending: 0 }) },
    }
  }

  action skipUpload(job: int): bool = {
    val jobState = s.runs.get(job)
    val group = s.groups.get(jobState.index)
    all {
      jobState.phase == Publishing and group.running == job and jobState.observation == ExistingVerified,
      s' = { ...s, runs: s.runs.put(job, { ...jobState, phase: AwaitingVerify }),
        groups: s.groups.put(jobState.index, { ...group, running: 0 }) },
    }
  }

  // A reply summarizes the terminal outcome for one file after uploader retries.
  action send(job: int, reply: Reply): bool = {
    val jobState = s.runs.get(job)
    val group = s.groups.get(jobState.index)
    val duplicate = group.files.contains(jobState.nextWheel)
    val failure = if (duplicate) Duplicate else if (reply == Acknowledged) NoFailure else UploadFailed
    val phase = if (failure != NoFailure) Failed
      else if (jobState.nextWheel == wheels.size()) AwaitingVerify else Publishing
    val files = if (duplicate or reply.in(Set(Refused, Unresolved))) group.files
      else group.files.union(Set(jobState.nextWheel))
    val unresolved = if (not(duplicate) and reply == Unresolved)
      group.unresolved.union(Set({ job: job, wheel: jobState.nextWheel })) else group.unresolved
    all {
      jobState.phase == Publishing and group.running == job and jobState.observation == MetadataAbsent,
      s' = { ...s, runs: s.runs.put(job, { ...jobState, phase: phase, failure: failure,
        nextWheel: if (phase == Publishing) jobState.nextWheel + 1 else jobState.nextWheel }),
        groups: s.groups.put(jobState.index, { ...group, files: files, unresolved: unresolved,
          running: if (phase == Publishing) job else 0 }) },
    }
  }

  // The index can finish an unresolved submission after its publisher exits.
  action settleUpload(index: Index, job: int, wheel: int, stored: bool): bool = {
    val group = s.groups.get(index)
    val ticket = { job: job, wheel: wheel }
    all {
      group.unresolved.contains(ticket),
      s' = { ...s, groups: s.groups.put(index, { ...group,
        files: if (stored) group.files.union(Set(wheel)) else group.files,
        unresolved: group.unresolved.exclude(Set(ticket)) }) },
    }
  }

  action verify(job: int, succeeded: bool): bool = {
    val jobState = s.runs.get(job)
    val verified = { ...jobState, testVerified: jobState.index == TestPyPI or jobState.testVerified }
    all {
      jobState.phase == AwaitingVerify,
      not(succeeded) or s.groups.get(jobState.index).files == wheels,
      s' = { ...s, runs: s.runs.put(job,
        if (not(succeeded)) { ...jobState, phase: Failed, failure: VerificationFailed }
        else if (jobState.index == TestPyPI and jobState.productionRequested)
          { ...verified, index: Production, phase: Inspecting, observation: Unobserved, nextWheel: 1 }
        else { ...verified, phase: Done }) },
    }
  }

  action step = any {
    {
      nondet job = jobs.oneOf()
      nondet production = Bool.oneOf()
      start(job, production)
    },
    {
      nondet job = jobs.oneOf()
      nondet observation = Set(MetadataAbsent, ExistingVerified, Invalid).oneOf()
      inspect(job, observation)
    },
    {
      nondet job = jobs.oneOf()
      any { queue(job), skipUpload(job) }
    },
    {
      nondet index = indexes.oneOf()
      acquire(index)
    },
    {
      nondet job = jobs.oneOf()
      nondet reply = Set(Acknowledged, Refused, CommittedWithoutReply, Unresolved).oneOf()
      send(job, reply)
    },
    {
      nondet index = indexes.oneOf()
      nondet job = jobs.oneOf()
      nondet wheel = wheels.oneOf()
      nondet accepted = Bool.oneOf()
      settleUpload(index, job, wheel, accepted)
    },
    {
      nondet job = jobs.oneOf()
      nondet matches = Bool.oneOf()
      verify(job, matches)
    },
  }

  action staleInspectionStep = {
    val first = s.runs.get(1)
    val second = s.runs.get(2)
    if (first.phase == Dormant) start(1, false)
    else if (second.phase == Dormant) start(2, false)
    else if (first.phase == Inspecting) inspect(1, MetadataAbsent)
    else if (second.phase == Inspecting) inspect(2, MetadataAbsent)
    else if (first.phase == Inspected) queue(1)
    else if (first.phase == Queued) acquire(TestPyPI)
    else if (second.phase == Inspected) queue(2)
    else if (first.phase == Publishing) send(1, Acknowledged)
    else if (second.phase == Queued) acquire(TestPyPI)
    else if (second.phase == Publishing) send(2, Acknowledged)
    else verify(1, true)
  }

  action pendingReplacementStep = {
    val first = s.runs.get(1)
    val second = s.runs.get(2)
    val third = s.runs.get(3)
    if (first.phase == Dormant) start(1, false)
    else if (first.phase == Inspecting) inspect(1, MetadataAbsent)
    else if (first.phase == Inspected) queue(1)
    else if (first.phase == Queued) acquire(TestPyPI)
    else if (second.phase == Dormant) start(2, false)
    else if (second.phase == Inspecting) inspect(2, MetadataAbsent)
    else if (second.phase == Inspected) queue(2)
    else if (third.phase == Dormant) start(3, false)
    else if (third.phase == Inspecting) inspect(3, MetadataAbsent)
    else queue(3)
  }

  action lateAcceptanceStep = {
    val first = s.runs.get(1)
    val second = s.runs.get(2)
    if (first.phase == Dormant) start(1, false)
    else if (first.phase == Inspecting) inspect(1, MetadataAbsent)
    else if (first.phase == Inspected) queue(1)
    else if (first.phase == Queued) acquire(TestPyPI)
    else if (first.phase == Publishing) send(1, Unresolved)
    else if (second.phase == Dormant) start(2, false)
    else if (second.phase == Inspecting) inspect(2, MetadataAbsent)
    else if (second.phase == Inspected) queue(2)
    else if (second.phase == Queued) acquire(TestPyPI)
    else if (s.groups.get(TestPyPI).unresolved.contains({ job: 1, wheel: 1 }))
      settleUpload(TestPyPI, 1, 1, true)
    else send(2, Acknowledged)
  }

  action lostLastReplyStep = {
    val first = s.runs.get(1)
    val recovery = s.runs.get(2)
    if (first.phase == Dormant) start(1, true)
    else if (first.phase == Inspecting) inspect(1, MetadataAbsent)
    else if (first.phase == Inspected) queue(1)
    else if (first.phase == Queued) acquire(TestPyPI)
    else if (first.phase == Publishing)
      send(1, if (first.nextWheel == wheels.size()) CommittedWithoutReply else Acknowledged)
    else if (recovery.phase == Dormant) start(2, true)
    else if (recovery.phase == Inspecting and recovery.index == TestPyPI) inspect(2, ExistingVerified)
    else if (recovery.phase == Inspected) queue(2)
    else if (recovery.phase == Queued) acquire(TestPyPI)
    else if (recovery.phase == Publishing) skipUpload(2)
    else verify(2, true)
  }

  action trustsUploadWithoutVerificationStep = {
    val jobState = s.runs.get(1)
    if (jobState.phase == Dormant) start(1, true)
    else if (jobState.phase == Inspecting) inspect(1, MetadataAbsent)
    else if (jobState.phase == Inspected) queue(1)
    else if (jobState.phase == Queued) acquire(TestPyPI)
    else if (jobState.phase == Publishing) send(1, Acknowledged)
    else all {
      jobState.phase == AwaitingVerify,
      s' = { ...s, runs: s.runs.put(1, { ...jobState, index: Production, phase: Inspecting }) },
    }
  }

  val Safety = all {
    indexes.forall(index => {
      val group = s.groups.get(index)
      all {
        group.files.subseteq(wheels),
        group.unresolved.forall(ticket =>
          ticket.job.in(jobs) and ticket.wheel.in(wheels) and
            s.runs.get(ticket.job).index == index and s.runs.get(ticket.job).failure == UploadFailed),
        (group.running != 0) implies group.running != group.pending,
        if (group.running == 0) true
          else s.runs.get(group.running).index == index and s.runs.get(group.running).phase == Publishing,
        if (group.pending == 0) true
          else s.runs.get(group.pending).index == index and s.runs.get(group.pending).phase == Queued,
      }
    }),
    jobs.forall(job => {
      val jobState = s.runs.get(job)
      val group = s.groups.get(jobState.index)
      all {
        (jobState.phase == Publishing) iff (group.running == job),
        (jobState.phase == Queued) iff (group.pending == job),
        (jobState.index == Production) implies (jobState.testVerified and jobState.productionRequested),
        (jobState.phase == AwaitingVerify or jobState.phase == Done) implies group.files == wheels,
        (jobState.failure != NoFailure) iff (jobState.phase == Failed),
      }
    }),
  }
}
