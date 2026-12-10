// Reservation jobs for two commits on main. Version numbers preserve the
// stable-version ordering and one modeled increment stands for a patch bump.
module ReleaseTagReservation {
  type Phase = Idle | Staged | Advertised | Retry | Done | Superseded | Failed
  type Reply = Receipt | Lost | RemoteFailure | TimedOutApplied | TimedOutUnapplied
  type Worker = { phase: Phase, commit: int, lease: int, version: int, attempts: int,
    updateFrontier: bool, createTag: bool }
  type Commands = { commit: int, lease: int, version: int, updateFrontier: bool, createTag: bool }
  type State = { frontier: int, tags: int -> int, workers: int -> Worker, pending: Set[Commands] }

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

  action init = s' = {
    frontier: 0, tags: versions.mapBy(_ => 0), workers: jobs.mapBy(_ => idleWorker), pending: Set(),
  }

  pure def readProposal(state: State, worker: Worker, commit: int, floor: int): Worker = {
    val existing = existingTag(state.tags, commit)
    val latest = latestTag(state.tags)
    val latestCommit = if (latest == 0) 0 else state.tags.get(latest)
    val version = larger(floor, latest + 1)
    if (existing != 0) { ...worker, phase: Done, commit: commit, version: existing }
    else if (worker.attempts == maxAttempts) { ...worker, phase: Failed }
    else if (commit < state.frontier or commit < latestCommit)
      { ...worker, phase: Superseded, commit: commit }
    else { ...idleWorker, phase: Staged, commit: commit, lease: state.frontier,
      version: version, attempts: worker.attempts + 1 }
  }

  action prepareWithFloor(job: int, commit: int, floor: int): bool = {
    val worker = s.workers.get(job)
    val prepared = readProposal(s, worker, commit, floor)
    all {
      worker.phase == Idle or (worker.phase == Retry and worker.commit == commit),
      prepared.phase != Staged or versions.contains(prepared.version),
      s' = { ...s, workers: s.workers.put(job, prepared) },
    }
  }

  action prepare(job: int, commit: int): bool = prepareWithFloor(job, commit, committedFloor(commit))

  pure def workflowAvailable(state: State, job: int, commit: int): bool =
    jobs.exclude(Set(job)).forall(other => {
      val worker = state.workers.get(other)
      not(worker.commit == commit and worker.phase.in(Set(Staged, Advertised, Retry)))
    })

  // The release workflow holds one concurrency group for each main push SHA.
  action prepareInWorkflow(job: int, commit: int): bool =
    all { workflowAvailable(s, job, commit), prepare(job, commit) }

  pure def selectCommands(state: State, worker: Worker): Worker = {
    val tag = state.tags.get(worker.version)
    val move = state.frontier != worker.commit
    if ((not(move) or state.frontier == worker.lease) and (tag == 0 or tag == worker.commit))
      { ...worker, phase: Advertised, updateFrontier: move, createTag: tag == 0 }
    else { ...worker, phase: Retry }
  }

  pure def wireCommands(worker: Worker): Commands = {
    commit: worker.commit, lease: worker.lease, version: worker.version,
    updateFrontier: worker.updateFrontier, createTag: worker.createTag,
  }

  pure def canReceive(state: State, commands: Commands): bool =
    (not(commands.updateFrontier) or state.frontier == commands.lease) and
    (not(commands.createTag) or state.tags.get(commands.version) == 0)

  pure def install(state: State, commands: Commands): State = { ...state,
    frontier: if (commands.updateFrontier) commands.commit else state.frontier,
    tags: if (commands.createTag) state.tags.put(commands.version, commands.commit) else state.tags,
  }

  pure def applyCommands(state: State, job: int, worker: Worker, reply: Reply): State = {
    val commands = wireCommands(worker)
    val accepted = worker.phase == Advertised and reply.in(Set(Receipt, Lost, TimedOutApplied)) and
      canReceive(state, commands)
    val settled = { ...worker, phase: if (accepted and reply == Receipt) Done else Retry,
      updateFrontier: false, createTag: false }
    val updated = if (accepted) install(state, commands) else state
    { ...updated, workers: state.workers.put(job, settled) }
  }

  action advertisePush(job: int): bool = {
    val worker = s.workers.get(job)
    all {
      worker.phase == Staged,
      s' = { ...s, workers: s.workers.put(job, selectCommands(s, worker)) },
    }
  }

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
        workers: s.workers.put(job, { ...worker, phase: Retry,
          updateFrontier: false, createTag: false }) },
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
    all { worker.phase == Staged, s' = applyCommands(s, job, selectCommands(s, worker), reply) }
  }

  action step = {
    nondet job = jobs.oneOf()
    nondet commit = commits.oneOf()
    nondet reply = Set(Receipt, Lost, RemoteFailure, TimedOutApplied, TimedOutUnapplied).oneOf()
    nondet reachesServer = Set(false, true).oneOf()
    any { prepareInWorkflow(job, commit), advertisePush(job), receivePush(job, reply),
      timeOutBeforeReceive(job), settleLate(reachesServer, false) }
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
