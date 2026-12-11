// Reservation jobs for two commits on main. Version numbers preserve the
// stable-version ordering and one modeled increment stands for a patch bump.
module ReleaseTagReservation {
  type Phase = Idle | Staged | Advertised | Retry | Done | Superseded | Failed
  type Reply = Receipt | Lost | RemoteFailure | TimedOutApplied | TimedOutUnapplied
  type Worker = { phase: Phase, commit: int, lease: int, version: int, attempts: int,
    updateFrontier: bool, createTag: bool }
  type Commands = { commit: int, lease: int, version: int, updateFrontier: bool, createTag: bool }
  type Visibility = Complete | FrontierFirst | TagFirst
  type RefView = { frontier: int, tags: int -> int }
  type State = { frontier: int, tags: int -> int, workers: int -> Worker, pending: Set[Commands],
    priorFrontier: int, newestTag: int }

  var s: State

  pure val jobs = Set(1, 2, 3)
  pure val commits = Set(1, 2)
  pure val versions = 1.to(4)
  // Two attempts expose both retry paths and the final lookup. Production has five.
  pure val maxAttempts = 2

  // Each clean checkout reads the manifest from the commit it is releasing.
  pure def committedFloor(commit: int): int = if (commit == 1) 2 else 1
  pure def larger(a: int, b: int): int = if (a > b) a else b

  pure def latestTag(tags: int -> int): int =
    versions.filter(version => tags.get(version) != 0).fold(0, (best, version) => larger(best, version))

  pure def existingTag(tags: int -> int, commit: int): int =
    versions.filter(version => tags.get(version) == commit).fold(0, (best, version) => larger(best, version))

  pure val idleWorker: Worker = { phase: Idle, commit: 0, lease: 0, version: 0, attempts: 0,
    updateFrontier: false, createTag: false }

  pure def forRetry(worker: Worker): Worker =
    { ...idleWorker, phase: Retry, commit: worker.commit, attempts: worker.attempts }

  action init = s' = {
    frontier: 0, tags: versions.mapBy(_ => 0), workers: jobs.mapBy(_ => idleWorker), pending: Set(),
    priorFrontier: 0, newestTag: 0,
  }

  pure def view(state: State, visibility: Visibility): RefView = match visibility {
    | Complete => { frontier: state.frontier, tags: state.tags }
    | FrontierFirst => { frontier: state.frontier, tags: state.tags.put(state.newestTag, 0) }
    | TagFirst => { frontier: state.priorFrontier, tags: state.tags }
  }

  pure def readProposal(refs: RefView, worker: Worker, commit: int, floor: int,
      checkFrontier: bool): Worker = {
    val existing = existingTag(refs.tags, commit)
    val latest = latestTag(refs.tags)
    val latestCommit = if (latest == 0) 0 else refs.tags.get(latest)
    val version = larger(floor, latest + 1)
    if (existing != 0) { ...worker, phase: Done, commit: commit, version: existing }
    else if (worker.attempts == maxAttempts) { ...worker, phase: Failed }
    else if (commit < refs.frontier or commit < latestCommit)
      { ...worker, phase: Superseded, commit: commit }
    else if (checkFrontier and refs.frontier != 0 and existingTag(refs.tags, refs.frontier) == 0)
      { ...idleWorker, phase: Retry, commit: commit, attempts: worker.attempts + 1 }
    else { ...idleWorker, phase: Staged, commit: commit, lease: refs.frontier,
      version: version, attempts: worker.attempts + 1 }
  }

  action prepareRead(job: int, commit: int, floor: int, visibility: Visibility, checkFrontier: bool): bool = {
    val worker = s.workers.get(job)
    val prepared = readProposal(view(s, visibility), worker, commit, floor, checkFrontier)
    all {
      visibility == Complete or s.newestTag != 0,
      worker.phase == Idle or (worker.phase == Retry and worker.commit == commit),
      prepared.phase != Staged or versions.contains(prepared.version),
      s' = { ...s, workers: s.workers.put(job, prepared) },
    }
  }

  action prepareWithFloor(job: int, commit: int, floor: int): bool =
    prepareRead(job, commit, floor, Complete, true)

  action prepare(job: int, commit: int): bool = prepareWithFloor(job, commit, committedFloor(commit))

  pure def workflowAvailable(state: State, job: int, commit: int): bool =
    jobs.exclude(Set(job)).forall(other => {
      val worker = state.workers.get(other)
      not(worker.commit == commit and worker.phase.in(Set(Staged, Advertised, Retry)))
    })

  // The release workflow holds one concurrency group for each main push SHA.
  action prepareInWorkflow(job: int, commit: int): bool =
    all { workflowAvailable(s, job, commit), prepare(job, commit) }

  action prepareVisible(job: int, commit: int, visibility: Visibility, checkFrontier: bool): bool =
    all { workflowAvailable(s, job, commit), prepareRead(job, commit, committedFloor(commit), visibility, checkFrontier) }

  pure def selectCommands(refs: RefView, worker: Worker): Worker = {
    val tag = refs.tags.get(worker.version)
    val move = refs.frontier != worker.commit
    if ((not(move) or refs.frontier == worker.lease) and (tag == 0 or tag == worker.commit))
      { ...worker, phase: Advertised, updateFrontier: move, createTag: tag == 0 }
    else forRetry(worker)
  }

  pure def wireCommands(worker: Worker): Commands = {
    commit: worker.commit, lease: worker.lease, version: worker.version,
    updateFrontier: worker.updateFrontier, createTag: worker.createTag,
  }

  pure def canReceive(state: State, commands: Commands): bool =
    (not(commands.updateFrontier) or state.frontier == commands.lease) and
    (not(commands.createTag) or state.tags.get(commands.version) == 0)

  pure def install(state: State, commands: Commands): State =
    if (commands.updateFrontier or commands.createTag) { ...state,
      frontier: if (commands.updateFrontier) commands.commit else state.frontier,
      tags: if (commands.createTag) state.tags.put(commands.version, commands.commit) else state.tags,
      priorFrontier: state.frontier,
      newestTag: if (commands.updateFrontier and commands.createTag) commands.version else 0,
    } else state

  pure def applyCommands(state: State, job: int, worker: Worker, reply: Reply): State = {
    val commands = wireCommands(worker)
    val accepted = worker.phase == Advertised and reply.in(Set(Receipt, Lost, TimedOutApplied)) and
      canReceive(state, commands)
    val settled = if (accepted and reply == Receipt) { ...worker, phase: Done, lease: 0,
      updateFrontier: false, createTag: false } else forRetry(worker)
    val updated = if (accepted) install(state, commands) else state
    { ...updated, workers: state.workers.put(job, settled) }
  }

  action advertiseVisible(job: int, visibility: Visibility): bool = {
    val worker = s.workers.get(job)
    all {
      visibility == Complete or s.newestTag != 0,
      worker.phase == Staged,
      s' = { ...s, workers: s.workers.put(job, selectCommands(view(s, visibility), worker)) },
    }
  }

  action advertisePush(job: int): bool = advertiseVisible(job, Complete)

  action receivePush(job: int, reply: Reply): bool = {
    val worker = s.workers.get(job)
    all { worker.phase == Advertised, s' = applyCommands(s, job, worker, reply) }
  }

  // The client can continue before the server decides on its commands.
  // Identical pending commands have the same observable potential ref update.
  action timeOutBeforeReceive(job: int): bool = {
    val worker = s.workers.get(job)
    all {
      worker.phase == Advertised,
      s' = { ...s, pending: s.pending.union(Set(wireCommands(worker))),
        workers: s.workers.put(job, forRetry(worker)) },
    }
  }

  action settleLate(reachesServer: bool, reselect: bool): bool = {
    nondet original = s.pending.oneOf()
    val candidate = if (reselect and s.frontier == original.commit)
      { ...original, updateFrontier: false } else original
    val updated = if (reachesServer and canReceive(s, candidate)) install(s, candidate) else s
    s' = { ...updated, pending: s.pending.exclude(Set(original)) }
  }

  // Scenarios without a concurrent receive can select and apply in one step.
  action push(job: int, reply: Reply): bool = {
    val worker = s.workers.get(job)
    all { worker.phase == Staged, s' = applyCommands(s, job, selectCommands(view(s, Complete), worker), reply) }
  }

  // Jobs are interchangeable until they start. Assign the lowest idle ID
  // first so the general exploration does not enumerate renamings of jobs.
  pure def nextIdle(state: State, job: int): bool =
    jobs.forall(other => other >= job or state.workers.get(other).phase != Idle)

  action step = any {
    {
      nondet job = jobs.oneOf()
      nondet commit = commits.oneOf()
      nondet visibility = Set(Complete, FrontierFirst, TagFirst).oneOf()
      all {
        s.workers.get(job).phase != Idle or nextIdle(s, job),
        prepareVisible(job, commit, visibility, true),
      }
    },
    {
      nondet job = jobs.oneOf()
      nondet visibility = Set(Complete, FrontierFirst, TagFirst).oneOf()
      advertiseVisible(job, visibility)
    },
    {
      nondet job = jobs.oneOf()
      // The settled timeout replies induce the same states as Lost and RemoteFailure.
      nondet reply = Set(Receipt, Lost, RemoteFailure).oneOf()
      receivePush(job, reply)
    },
    {
      nondet job = jobs.oneOf()
      timeOutBeforeReceive(job)
    },
    {
      nondet reachesServer = Set(false, true).oneOf()
      settleLate(reachesServer, false)
    },
  }

  action sameTargetScenario(secondFloor: int): bool =
    if (s.workers.get(1).phase == Idle) prepare(1, 1)
    else if (s.workers.get(2).phase == Idle) prepareWithFloor(2, 1, secondFloor)
    else if (s.workers.get(1).phase == Staged) push(1, Receipt)
    else push(2, Receipt)

  action sameCommitStep =
    if (s.workers.get(1).phase == Idle) prepareInWorkflow(1, 1)
    else if (s.workers.get(1).phase == Staged) push(1, Receipt)
    else prepareInWorkflow(2, 1)
  action mutableManifestStep = sameTargetScenario(1)

  // Even clean checkouts can propose different versions for the same commit
  // if a third job reserves an older commit between their remote observations.
  action overlappingSameCommitStep =
    if (s.workers.get(1).phase == Idle) prepare(1, 2)
    else if (s.workers.get(2).phase == Idle) prepare(2, 1)
    else if (s.workers.get(2).phase == Staged) push(2, Receipt)
    else if (s.workers.get(3).phase == Idle) prepare(3, 2)
    else if (s.workers.get(3).phase == Staged) push(3, Receipt)
    else push(1, Receipt)

  action newerWinsStep =
    if (s.workers.get(1).phase.in(Set(Idle, Retry))) prepare(1, 1)
    else if (s.workers.get(2).phase == Idle) prepare(2, 2)
    else if (s.workers.get(2).phase == Staged) push(2, Receipt)
    else push(1, Receipt)

  action lostAcknowledgementStep =
    if (s.workers.get(1).phase == Idle) prepare(1, 1)
    else if (s.workers.get(1).phase == Staged) push(1, Lost)
    else if (s.workers.get(2).phase == Idle) prepare(2, 2)
    else if (s.workers.get(2).phase == Staged) push(2, Receipt)
    else prepare(1, 1)

  action timeoutThenFinalReadStep =
    if (s.workers.get(1).phase == Staged)
      push(1, if (s.workers.get(1).attempts == 1) TimedOutUnapplied else TimedOutApplied)
    else prepareInWorkflow(1, 1)

  action lateAfterRetry(reselect: bool): bool = {
    val first = s.workers.get(1)
    val older = s.workers.get(2)
    if (first.phase == Idle) prepareInWorkflow(1, 2)
    else if (first.phase == Staged and first.attempts == 1) advertisePush(1)
    else if (first.phase == Advertised) timeOutBeforeReceive(1)
    else if (older.phase == Idle) prepareInWorkflow(2, 1)
    else if (older.phase == Staged) push(2, Receipt)
    else if (first.phase == Retry) prepareInWorkflow(1, 2)
    else if (first.phase == Staged) push(1, Receipt)
    else settleLate(true, reselect)
  }

  action lateAfterRetryStep = lateAfterRetry(false)
  action reselectsLateCommandsStep = lateAfterRetry(true)

  action frontierBeforeTag(checkFrontier: bool): bool = {
    val older = s.workers.get(1)
    val newer = s.workers.get(2)
    if (older.phase == Idle) prepareInWorkflow(1, 1)
    else if (older.phase == Staged) push(1, Receipt)
    else if (newer.phase == Idle) prepareVisible(2, 2, FrontierFirst, checkFrontier)
    else if (newer.phase == Retry) prepareInWorkflow(2, 2)
    else push(2, Receipt)
  }

  action frontierBeforeTagStep = frontierBeforeTag(true)
  action assumesFrontierCompleteStep = frontierBeforeTag(false)

  action receiveConflictStep =
    if (s.workers.get(1).phase == Idle) prepareInWorkflow(1, 2)
    else if (s.workers.get(1).phase == Staged) advertisePush(1)
    else if (s.workers.get(2).phase == Idle) prepareInWorkflow(2, 1)
    else if (s.workers.get(2).phase == Staged) push(2, Receipt)
    else if (s.workers.get(1).phase == Advertised) receivePush(1, Receipt)
    else prepareInWorkflow(1, 2)

  val Safety = {
    val latest = latestTag(s.tags)
    all {
      (latest == 0) iff (s.frontier == 0),
      if (latest != 0) s.tags.get(latest) == s.frontier else true,
      versions.forall(version => s.tags.get(version) <= s.frontier),
      commits.forall(commit => versions.filter(version => s.tags.get(version) == commit).size() <= 1),
      jobs.forall(job => {
        val worker = s.workers.get(job)
        all {
          worker.attempts <= maxAttempts,
          if (worker.phase == Done) s.tags.get(worker.version) == worker.commit else true,
        }
      }),
    }
  }
}
