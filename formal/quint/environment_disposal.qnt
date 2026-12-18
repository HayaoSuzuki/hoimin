// Refine managed_environment.destroy. The waiter owns observation only.
// Reaping and output certificates are supplied by process supervision.
module environment_disposal {
  type Phase = Owed | Registered | Running | Removed | Failed | Unknown | TimedOut | Incomplete
  type Slot = {phase: Phase, registrations: int, launches: int, failed: bool}
  pure val workers = Set(0, 1)
  var s: {sealed: bool, reaped: bool, drained: bool, owner: bool, detached: bool,
          slots: int -> Slot, unsafe: bool, expired: bool, observed: bool}
  action init = s' = {
    sealed: false, reaped: false, drained: false, owner: false, detached: false,
    slots: workers.mapBy(_ => {phase: Owed, registrations: 0, launches: 0, failed: false}),
    unsafe: false, expired: false, observed: false
  }
  val quiet = s.sealed and s.reaped and s.drained
  val busy = workers.exists(w => Set(Registered, Running).contains(s.slots.get(w).phase))
  action begin = all {not(s.owner), s' = s.with("owner", true).with("sealed", true)}
  action reap = all {s.sealed, not(s.reaped), s' = s.with("reaped", true)}
  action drain = all {s.sealed, not(s.drained), s' = s.with("drained", true)}
  action leave = all {s.owner, s' = s.with("owner", false).with("detached", s.detached or busy)}
  action register(skipProof: bool): bool = all {
    s.owner, quiet or skipProof, not(busy),
    workers.exists(w => s.slots.get(w).phase == Owed),
    s' = s.with("slots", workers.mapBy(w => {
      val x = s.slots.get(w)
      if (x.phase == Owed) x.with("phase", Registered).with("registrations", x.registrations+1)
      else x
    })).with("unsafe", not(quiet))
  }
  action cutoff(w: int): bool = all {
    s.slots.get(w).phase == Registered,
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", Owed))).with("expired", true)
  }
  action launch(w: int): bool = all {
    s.slots.get(w).phase == Registered,
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", Running).with("launches", x.launches+1)))
  }
  action finish(w: int, result: Phase): bool = all {
    s.slots.get(w).phase == Running, Set(Removed, Failed, Unknown, TimedOut, Incomplete).contains(result),
    s' = s.with("slots", s.slots.setBy(w, x => x.with("phase", result).with("failed", result != Removed)))
  }
  action observe(forget: bool): bool = all {
    s.owner, not(busy),
    s' = s.with("owner", false).with("observed", true)
      .with("slots", if (forget) s.slots.setBy(0, x => x.with("phase", Removed)) else s.slots)
  }
  val retry = s.expired and s.slots.get(0).registrations > 1
  val lostWaiter = s.detached and not(s.owner) and busy
  val mixed = s.slots.get(0).failed and s.slots.get(1).phase == Removed
  val retained = s.observed and s.slots.get(0).phase == Unknown
  // A missing receipt and a known timeout both prohibit a second start.
  // Only the second supplies evidence of a specific cause.
  pure def issue(p: Phase): Phase =
    if (p == Registered or p == Running) Unknown else p
  val issues = workers.filter(w => s.slots.get(w).phase != Removed)
    .map(w => (w, issue(s.slots.get(w).phase)))
  pure def faithful(slots: int -> Slot, snapshot: Set[(int, Phase)]): bool =
    snapshot == workers.filter(w => slots.get(w).phase != Removed).map(w => {
      val p = slots.get(w).phase
      (w, if (p == Registered or p == Running) Unknown else p)
    })
  val differentCauses = issues.contains((0, Failed)) and issues.contains((1, TimedOut))
  val partialCutoff = issues == Set((1, Owed)) and s.expired
  // Project the two origins onto workers 0 (baseline) and 1 (mutant).
  // A close timeout is distinct from losing the termination altogether.
  pure val terminations = Set(Removed, Failed, TimedOut)
  pure def hookEvidence(w: int, t: Phase, complete: bool, inherit: bool): (Phase, bool) =
    (if (inherit and w == 0 and not(complete)) Unknown else t, complete)
  pure def preserves(inherit: bool): bool =
    terminations.forall(t => Set(true, false).forall(c =>
      workers.forall(w => hookEvidence(w, t, c, inherit) == (t, c))))
  action incompleteHook(w: int, t: Phase): bool = {
    val e = hookEvidence(w, t, false, false)
    finish(w, if (e._1 == Unknown) Unknown else Incomplete)
  }
  // A prepared diagnostic is still pending. Dispatch freezes the batch.
  // Zero denotes no attempt or no acknowledgement. IDs 1 and 2 are distinct.
  type Batch = {held: bool, effect: int, writes: int}
  pure def send(b: Batch, id: int, retryLost: bool): Batch =
    if (b.held and (b.effect == 0 or retryLost))
      {held: true, effect: id, writes: b.writes + 1}
    else b
  pure def settle(b: Batch, ack: int, acceptAny: bool): Batch =
    if (b.effect != 0 and (b.effect == ack or acceptAny)) b.with("held", false)
    else b
  pure def deliverySafe(retryLost: bool, acceptAny: bool): bool =
    Set(true, false).forall(p => Set(1, 2).forall(id => Set(0, 1, 2).forall(ack => {
      val start = {held: p, effect: 0, writes: 0}
      val sent = send(settle(start, ack, acceptAny), id, retryLost)
      val endState = send(settle(sent, ack, acceptAny), 2, retryLost)
      all {
        endState.writes == (if (p) 1 else 0),
        endState.held == (p and id != ack),
        endState.effect == sent.effect
      }
    })))
  pure def routes(pending: bool, receipt: bool, delivered: bool): (bool, bool, bool) = {
    val id = if (receipt) 1 else 2
    val sent = send({held: pending, effect: 0, writes: 0}, id, false)
    val done = settle(sent, if (delivered) id else 0, false)
    (done.effect == 1 and not(done.held), done.effect == 2 and not(done.held), done.held)
  }
  pure def uniqueReason(duplicate: bool): bool =
    Set(true, false).forall(a => Set(true, false).forall(b =>
      (if (a) 1 else 0) + (if (b and (not(a) or duplicate)) 1 else 0)
        == (if (a or b) 1 else 0)))
  val bothIncomplete = workers.forall(w => s.slots.get(w).phase == Incomplete)
  val Safety = all {
    faithful(s.slots, issues), not(s.unsafe), busy implies quiet,
    workers.forall(w => {
      val x = s.slots.get(w)
      all {
        x.launches <= 1, x.launches <= x.registrations,
        x.failed iff Set(Failed, Unknown, TimedOut, Incomplete).contains(x.phase),
        (x.launches == 0) iff Set(Owed, Registered).contains(x.phase)
      }
    })
  }
  action forgetFailureStep =
    if (not(s.sealed)) begin
    else if (not(s.reaped)) reap
    else if (not(s.drained)) drain
    else if (s.slots.get(0).phase == Owed) register(false)
    else if (s.slots.get(0).phase == Registered) launch(0)
    else if (s.slots.get(0).phase == Running) finish(0, Failed)
    else if (busy) cutoff(1)
    else observe(true)
  action advance(w: int): bool = any {
    cutoff(w), launch(w), finish(w, Removed), finish(w, Failed), finish(w, Unknown),
    finish(w, TimedOut), incompleteHook(w, Failed)
  }
  action step = any {begin, reap, drain, leave, register(false), advance(0), advance(1), observe(false)}
}
