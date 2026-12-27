// Refine managed_environment.destroy. The waiter owns observation only.
// Reaping and output certificates are supplied by process supervision.
module environment_disposal {
  type Phase = Owed | Registered | Rejected | Running | Removed | Failed | Unknown | TimedOut | Incomplete
             | Awaiting
  type Slot = {phase: Phase, registrations: int, launches: int, failed: bool}
  pure val workers = Set(0, 1)
  // Pool.shutdown calls submit_pending once per owner. A cutoff returns
  // the individual command without renewing that owner's grant.
  var s: {sealed: bool, reaped: bool, drained: bool, owner: bool, batches: int, detached: bool,
          lostReap: bool, lostOutput: bool,
          slots: int -> Slot, unsafe: bool, observed: bool,
          grants: int, cutoffs: int, localSteps: int,
          polls: int, timeouts: int, last: int -> Phase}
  action init = s' = {
    sealed: false, reaped: false, drained: false, owner: false, batches: 0, detached: false,
    lostReap: false, lostOutput: false,
    slots: workers.mapBy(_ => {phase: Owed, registrations: 0, launches: 0, failed: false}),
    grants: 0, cutoffs: 0, localSteps: 0,
    unsafe: false, observed: false, polls: 0, timeouts: 0, last: workers.mapBy(_ => Owed)
  }
  val quiet = s.sealed and s.reaped and s.drained
  val intact = not(s.lostReap or s.lostOutput)
  val busy = workers.exists(w => Set(Registered, Running).contains(s.slots.get(w).phase))
  action begin = all {not(s.owner), s' = s.with("owner", true).with("sealed", true)}
  action reap = all {s.sealed, not(s.reaped), s' = s.with("reaped", true)}
  action drain = all {s.sealed, not(s.drained), s' = s.with("drained", true)}
  action leave = all {
    s.owner,
    s' = s.with("owner", false).with("batches", 0).with("detached", s.detached or busy)
  }
  val pending = workers.exists(w => s.slots.get(w).phase == Owed)
  // A registered cleanup may lose evidence after the original grant.
  // Already registered siblings keep their work. New grants recheck both flags.
  action loseReap = all { busy, not(s.lostReap), s' = s.with("lostReap", true) }
  action loseOutput = all { busy, not(s.lostOutput), s' = s.with("lostOutput", true) }
  val blockedRetry = s.owner and s.batches == 0 and quiet and not(intact) and not(busy) and pending
  // After drain, evidence loss is an obstacle exactly when a new
  // submission is still needed. Successful future receipts are possible.
  val canSettle = quiet and (intact or not(pending))
  val canClear = canSettle and workers.forall(w => not(s.slots.get(w).failed))
  val admittedAfterLoss = not(intact) and busy and canSettle
  val awaitingNextOwner = s.owner and s.batches == 1 and not(busy) and pending
  // A submission reserves all owed slots together. Keep the evidence
  // recorded in the state even for an invalid grant in a negative test.
  action submitPending = all {
    s.owner, not(busy), pending,
    s' = s.with("slots", workers.mapBy(w => {
      val x = s.slots.get(w)
      if (x.phase == Owed) x.with("phase", Registered).with("registrations", x.registrations+1)
      else x
    })).with("unsafe", s.unsafe or not(quiet and intact)).with("batches", s.batches + 1)
      .with("grants", s.grants + 1)
  }
  // One grant per owner. A retry needs fresh evidence and a new owner.
  action register = all { s.batches == 0, quiet, intact, submitPending }

  action cutoff(w: int): bool = all {
    s.slots.get(w).phase == Registered,
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", Owed))).with("cutoffs", s.cutoffs + 1)
  }
  // Only a deadline returns the command. A supervisor can reject argv
  // before spawn and publish a permanent error with zero launches.
  action rejectBeforeSpawn(w: int): bool = all {
    s.slots.get(w).phase == Registered,
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", Rejected).with("failed", true)))
      .with("localSteps", s.localSteps + 1)
  }
  action launch(w: int): bool = all {
    s.slots.get(w).phase == Registered,
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", Running).with("launches", x.launches+1)))
      .with("localSteps", s.localSteps + 1)
  }
  action finish(w: int, result: Phase): bool = all {
    s.slots.get(w).phase == Running, Set(Removed, Failed, Unknown, TimedOut, Incomplete).contains(result),
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", result).with("failed", result != Removed)))
      .with("localSteps", s.localSteps + 1)
  }
  // A returned hook keeps its payload. Every cleanup submission
  // replaces the worker's token, external start gate and deadline.
  type Hook = {worker: int, valid: bool, cancelled: bool, closed: bool, deadline: int}
  pure def refresh(h: Hook, deadline: int): Hook =
    h.with("cancelled", false).with("closed", false).with("deadline", deadline)
  pure def decision(h: Hook, entry: int, last: int, spawned: bool): Phase =
    if (h.cancelled) Rejected
    else if (entry >= h.deadline) Owed
    else if (not(h.valid) or h.closed) Rejected
    else if (last >= h.deadline) Owed
    else if (spawned) Running
    else Rejected
  action admitHook(h: Hook, entry: int, last: int, spawned: bool): bool = all {
    entry <= last, workers.contains(h.worker),
    {
      val outcome = decision(h, entry, last, spawned)
      if (outcome == Owed) cutoff(h.worker)
      else if (outcome == Rejected) rejectBeforeSpawn(h.worker)
      else launch(h.worker)
    }
  }

  action observe(forget: bool): bool = all {
    s.owner, not(busy),
    s' = s.with("owner", false).with("batches", 0).with("observed", true)
      .with("slots", if (forget) s.slots.setBy(0, x => x.with("phase", Removed)) else s.slots)
  }
  val retry = s.cutoffs > 0 and s.slots.get(0).registrations > 1
  val lostWaiter = s.detached and not(s.owner) and busy
  val mixed = s.slots.get(0).failed and s.slots.get(1).phase == Removed
  val retained = s.observed and s.slots.get(0).phase == Unknown
  // The registry shows Awaiting from registration through publication,
  // even after child exit. Unknown is a final loss of evidence.
  pure def issue(p: Phase): Phase =
    if (p == Registered or p == Running) Awaiting else p
  val issues = workers.filter(w => s.slots.get(w).phase != Removed)
    .map(w => (w, issue(s.slots.get(w).phase)))
  pure def faithful(slots: int -> Slot, snapshot: Set[(int, Phase)]): bool =
    snapshot == workers.filter(w => slots.get(w).phase != Removed).map(w => {
      val p = slots.get(w).phase
      (w, if (p == Registered or p == Running) Awaiting else p)
    })
  // The last budget-limited snapshot may come from a competing caller
  // or the owner itself. Removed represents the absence of an issue.
  val snapshot = workers.mapBy(w => issue(s.slots.get(w).phase))
  action capture(conflate: bool): bool = all {
    s.owner,
    s' = s.with("polls", s.polls + 1).with("last",
      if (conflate) workers.mapBy(w => {
        val p = snapshot.get(w)
        if (p == Awaiting) Unknown else p
      }) else snapshot)
  }
  action poll = capture(false)
  // A timed-out owner returns a report and releases the lock. It cannot
  // return a registered command to Owed on behalf of the supervised task.
  action ownerTimeout = all {
    s.owner, busy,
    s' = s.with("timeouts", s.timeouts + 1).with("last", snapshot)
      .with("owner", false).with("batches", 0).with("detached", true)
  }
  val repeatedTimeout = s.timeouts > 1
  val reportedBusy = workers.exists(w => s.last.get(w) == Awaiting)
  val reportedMixed = reportedBusy and workers.exists(w => s.last.get(w) == Failed)
  val sincePublished = reportedBusy and workers.exists(w =>
    s.last.get(w) == Awaiting and s.slots.get(w).failed)
  val differentCauses = issues.contains((0, Failed)) and issues.contains((1, TimedOut))
  val partialCutoff = issues == Set((1, Owed)) and s.cutoffs > 0
  val retainedPeer = retry and s.slots.get(1).phase == Failed and s.slots.get(1).registrations == 1
  val retryWithDetach = retainedPeer and s.detached and s.slots.get(0).phase == Removed
  val rejectedPeer = s.slots.get(0).phase == Rejected and s.slots.get(1).registrations > 1
  val rejectedAfterRetry = workers.exists(w =>
    s.slots.get(w).phase == Rejected and s.slots.get(w).registrations > 1)
  // Project the two origins onto workers 0 (baseline) and 1 (mutant).
  // A close timeout is distinct from losing the termination altogether.
  pure val terminations = Set(Removed, Failed, TimedOut)
  pure def hookEvidence(w: int, t: Phase, complete: bool, inherit: bool): (Phase, bool) =
    (if (inherit and w == 0 and not(complete)) Unknown else t, complete)
  pure def preserves(inherit: bool): bool =
    terminations.forall(t => Set(true, false).forall(c =>
      workers.forall(w => hookEvidence(w, t, c, inherit) == (t, c))))
  // A resource is ready only on a complete, successful receipt. The same
  // predicate certifies removal. A lost receipt cannot certify either.
  pure def admissionSafe(ignoreOutput: bool, swap: bool): bool =
    Set("create", "reset", "destroy").forall(phase =>
      Set(Removed, Failed, TimedOut, Unknown).forall(t =>
        Set(true, false).forall(complete => {
          val accepted = t == Removed and (complete or ignoreOutput)
          val selected = if (swap and phase == "reset") "create" else phase
          val failure = if (accepted) "" else selected
          all {
            accepted iff (complete and t == Removed),
            not(accepted) implies failure == phase
          }
        })))
  action incompleteHook(w: int, t: Phase): bool = {
    val e = hookEvidence(w, t, false, false)
    finish(w, if (e._1 == Unknown) Unknown else Incomplete)
  }
  // Pipe timeout makes the receipt incomplete even when the collector
  // joined. Workspace cleanup needs every collector's join evidence.
  pure def canRemove(joined: Set[int], incomplete: Set[int], inferFromOutput: bool): bool =
    workers.fold(true, (ok, w) => ok and
      (if (inferFromOutput) not(incomplete.contains(w)) else joined.contains(w)))
  pure def collectorSafe(inferFromOutput: bool): bool =
    workers.powerset().forall(joined => workers.powerset().forall(incomplete => {
      val possible = workers.forall(w => joined.contains(w) or incomplete.contains(w))
      possible implies (canRemove(joined, incomplete, inferFromOutput) iff joined == workers)
    }))

  val bothIncomplete = workers.forall(w => s.slots.get(w).phase == Incomplete)
  // One grant can register both IDs. Rejection settles the command
  // without a separate launch, so it pays two units in a single step.
  val localWork = workers.fold(0, (n, w) => {
    val p = s.slots.get(w).phase
    n + (if (p == Owed or p == Registered) 2 else if (p == Running) 1 else 0)
  })
  val rejected = workers.filter(w => s.slots.get(w).phase == Rejected).size()
  val balance = all {
    s.grants + (if (pending) 1 else 0) <= 1 + s.cutoffs,
    localWork + s.localSteps + rejected == 2 * workers.size(),
    (localWork == 0) iff (not(busy) and not(pending)),
    s.cutoffs == workers.fold(0, (n, w) => {
      val x = s.slots.get(w)
      n + x.registrations - (if (x.phase == Owed) 0 else 1)
    })
  }
  // Check the grant at submission time. Later evidence loss can block
  // a retry while a sibling is still completing the original grant.
  val grantSafety = all {
    not(s.unsafe), busy implies quiet, not(intact) implies quiet,
    s.batches == 0 or (s.batches == 1 and s.owner and quiet)
  }
  // A cutoff permits another registration. A rejected command has
  // consumed its registration even though its launch count is zero.
  def launchSafety(w: int): bool = {
    val x = s.slots.get(w)
    all {
      x.launches <= 1, x.launches <= x.registrations, x.registrations <= s.grants,
      (x.launches == 0) iff Set(Owed, Registered, Rejected).contains(x.phase),
      x.phase == Rejected implies (x.registrations > 0 and quiet)
    }
  }
  // Awaiting belongs to a snapshot. A final observation is permanent.
  def receiptSafety(w: int): bool = {
    val x = s.slots.get(w)
    val last = s.last.get(w)
    all {
      x.phase != Awaiting,
      not(Set(Owed, Awaiting).contains(last)) implies last == x.phase,
      last == Awaiting implies x.registrations > 0,
      x.failed iff Set(Rejected, Failed, Unknown, TimedOut, Incomplete).contains(x.phase)
    }
  }
  val Safety = all {
    balance, grantSafety,
    workers.forall(w => launchSafety(w) and receiptSafety(w)),
    faithful(s.slots, issues),
    s.timeouts > 0 implies (s.detached and quiet and (s.polls > 0 or reportedBusy))
  }

  action forgetFailureStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (s.slots.get(0).phase == Owed) register
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.slots.get(0).phase == Running) finish(0, Failed)
    else if (busy) cutoff(1)
    else observe(true)
  // One terminal failure, one pre-spawn cutoff. The second observer
  // submits only the pending worker and leaves before that child starts.
  action partialRetryStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (s.slots.get(1).phase == Owed) register
    else if (s.slots.get(1).phase == Registered) launch(1)
    else if (s.slots.get(1).phase == Running) finish(1, Failed)
    else if (s.cutoffs == 0) cutoff(0)
    else if (awaitingNextOwner) leave
    else if (s.slots.get(0).phase == Owed) {
      if (s.owner) register else begin
    }
    else if (s.owner and busy) leave
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.slots.get(0).phase == Running) finish(0, Removed)
    else if (not(s.owner) and not(s.observed)) begin
    else observe(false)
  // Worker 0 is rejected immediately. Worker 1 reaches the same error
  // after two deadlines and two fresh calls to shutdown.
  action rejectionStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (awaitingNextOwner) leave
    else if (not(s.owner)) begin
    else if (pending) register
    else if (s.slots.get(0).phase == Registered) rejectBeforeSpawn(0)
    else if (s.slots.get(1).registrations < 3) cutoff(1)
    else if (s.slots.get(1).phase == Registered) rejectBeforeSpawn(1)
    else observe(false)
  // Poll before and after each launch and after publication. The last
  // two polls see the same terminal failure and missing receipt.
  action pollStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (pending) register
    else if (s.polls == 0) poll
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.polls == 1) poll
    else if (s.slots.get(0).phase == Running) finish(0, Failed)
    else if (s.polls == 2) poll
    else if (s.slots.get(1).phase == Registered) launch(1)
    else if (s.polls == 3) poll
    else if (s.slots.get(1).phase == Running) finish(1, Unknown)
    else if (s.polls < 6) poll
    else observe(false)
  // Two owners time out on the same registration. Only the supervised
  // task's cutoff lets a third owner submit that worker again.
  action handoffStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (repeatedTimeout and s.cutoffs == 0) cutoff(1)
    else if (not(s.owner)) begin
    else if (pending) register
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.slots.get(0).phase == Running) finish(0, Failed)
    else if (not(repeatedTimeout)) ownerTimeout
    else if (s.slots.get(1).phase == Registered) launch(1)
    else if (s.slots.get(1).phase == Running) finish(1, Removed)
    else observe(false)
  // The first child has published. Lose one certificate while the
  // second registration is held, then let that command expire.
  action lostEvidenceStep(reapFailed: bool): bool =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (s.slots.get(0).phase == Owed) register
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.slots.get(0).phase == Running) finish(0, Failed)
    else if (intact) { if (reapFailed) loseReap else loseOutput }
    else if (busy) cutoff(1)
    else if (not(s.observed)) observe(false)
    else if (not(s.owner)) begin
    else if (s.polls < 2) poll
    else leave
  action reapLossStep = lostEvidenceStep(true)
  action outputLossStep = lostEvidenceStep(false)
  action advance(w: int): bool = any {
    cutoff(w), rejectBeforeSpawn(w), launch(w), finish(w, Removed), finish(w, Failed), finish(w, Unknown),
    finish(w, TimedOut), incompleteHook(w, Failed)
  }
  action step = any {
    begin, reap, drain, leave, register, advance(0), advance(1), observe(false), poll, ownerTimeout
  }
  action faultStep = any { step, loseReap, loseOutput }
}
