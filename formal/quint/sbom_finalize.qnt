// Distinct artifacts can have the same final SBOM name. A successful
// validation records the bytes read, and replace uses the current pathname.
module SbomFinalize {
  type Caller = A | B
  type Layout = Shared | PrivatePaths
  type Document = Absent | Fragment | File({ owner: Caller, valid: bool })
  type Phase = Waiting | Validating | Replacing | Cleaning | Done
  type Outcome = Pending | Published | WriteFailed | MissingCandidate | InvalidDocument |
    OtherArtifact | RenameFailed | CleanupFailed
  type Write = Valid | Invalid | PrefixFailure | Refused
  type Operation = WriteFile(Write) | Validate | Replace(bool) | Unlink(bool)
  type Event = { caller: Caller, operation: Operation }
  type Worker = { phase: Phase, checked: Document, moved: Document, outcome: Outcome }
  type State = { started: bool, layout: Layout, workers: Caller -> Worker,
    candidates: Caller -> Document, published: Document, steps: int }

  var s: State
  pure val callers = Set(A, B)
  pure val waiting: Worker = { phase: Waiting, checked: Absent, moved: Absent, outcome: Pending }
  pure val initial: State = { started: false, layout: Shared, workers: callers.mapBy(_ => waiting),
    candidates: callers.mapBy(_ => Absent), published: Absent, steps: 0 }
  pure def file(owner: Caller, valid: bool): Document = File({ owner: owner, valid: valid })
  action init = s' = initial

  action start(layout: Layout): bool = all {
    not(s.started),
    s' = { ...s, started: true, layout: layout },
  }

  pure def slot(layout: Layout, caller: Caller): Caller = if (layout == Shared) A else caller
  pure def event(caller: Caller, operation: Operation): Event = { caller: caller, operation: operation }
  val finalA = s.workers.get(A)
  val finalB = s.workers.get(B)

  pure def expected(operation: Operation): Phase = match operation {
    | WriteFile(_) => Waiting
    | Validate => Validating
    | Replace(_) => Replacing
    | Unlink(_) => Cleaning
  }

  pure def validateDocument(caller: Caller, candidate: Document): Outcome = match candidate {
    | Absent => MissingCandidate
    | Fragment => InvalidDocument
    | File(document) =>
      if (not(document.valid)) InvalidDocument else if (document.owner != caller) OtherArtifact else Pending
  }

  pure def act(caller: Caller, operation: Operation, worker: Worker, candidate: Document):
      { worker: Worker, candidate: Document, publish: Document } = match operation {
    | WriteFile(content) => {
      val failed = Set(PrefixFailure, Refused).contains(content)
      val bytes = if (content == Refused) candidate
        else if (content == PrefixFailure) Fragment else file(caller, content == Valid)
      { worker: { ...worker, phase: if (failed) Cleaning else Validating,
          outcome: if (failed) WriteFailed else Pending },
        candidate: bytes, publish: Absent }
    }
    | Validate => {
      val outcome = validateDocument(caller, candidate)
      { worker: if (outcome == Pending) { ...worker, phase: Replacing, checked: candidate }
          else { ...worker, phase: Cleaning, outcome: outcome }, candidate: candidate, publish: Absent }
    }
    | Replace(allowed) => {
      val result = if (not(allowed)) RenameFailed else if (candidate == Absent) MissingCandidate else Published
      val moved = if (result == Published) candidate else Absent
      { worker: { ...worker, phase: Cleaning, outcome: result, moved: moved },
        candidate: if (moved == Absent) candidate else Absent, publish: moved }
    }
    | Unlink(allowed) =>
      { worker: { ...worker, phase: Done, outcome: if (allowed) worker.outcome else CleanupFailed },
        candidate: if (allowed) Absent else candidate, publish: Absent }
  }

  action take(e: Event): bool = {
    val worker = s.workers.get(e.caller)
    val key = slot(s.layout, e.caller)
    val after = act(e.caller, e.operation, worker, s.candidates.get(key))
    all {
      s.started and worker.phase == expected(e.operation),
      s' = { ...s, workers: s.workers.put(e.caller, after.worker),
        candidates: s.candidates.put(key, after.candidate), steps: s.steps + 1,
        published: if (after.publish == Absent) s.published else after.publish },
    }
  }

  action choose(caller: Caller): bool = {
    nondet allowed = Set(false, true).oneOf()
    nondet content = Set(Valid, Invalid, PrefixFailure, Refused).oneOf()
    match s.workers.get(caller).phase {
      | Waiting => take(event(caller, WriteFile(content)))
      | Validating => take(event(caller, Validate))
      | Replacing => take(event(caller, Replace(allowed)))
      | Cleaning => take(event(caller, Unlink(allowed)))
      | Done => s' = s
    }
  }

  action step = if (not(s.started)) {
    nondet layout = Set(Shared, PrivatePaths).oneOf()
    start(layout)
  } else {
    nondet caller = callers.oneOf()
    choose(caller)
  }

  pure val race = [event(A, WriteFile(Valid)), event(A, Validate), event(B, WriteFile(Valid)),
    event(B, Validate), event(A, Replace(true)), event(A, Unlink(true)),
    event(B, Replace(true)), event(B, Unlink(true))]
  pure val invalidRace = [event(A, WriteFile(Valid)), event(A, Validate), event(B, WriteFile(Invalid)),
    event(A, Replace(true)), event(A, Unlink(true)), event(B, Validate), event(B, Unlink(true))]
  pure val earlyCleanup = [event(A, WriteFile(Valid)), event(A, Validate), event(A, Replace(true)),
    event(B, WriteFile(Valid)), event(A, Unlink(true)), event(B, Validate), event(B, Unlink(true))]
  pure val cleanupAfterMove = [event(A, WriteFile(Valid)), event(A, Validate), event(A, Replace(true)),
    event(A, Unlink(false))]

  action scenario(layout: Layout, events: List[Event]): bool =
    if (not(s.started)) start(layout)
    else if (s.steps < events.length()) take(events.nth(s.steps)) else s' = s

  action sharedReplacementStep = scenario(Shared, race)
  action privateReplacementStep = scenario(PrivatePaths, race)
  action invalidReplacementStep = scenario(Shared, invalidRace)
  action lateCleanupStep = scenario(Shared, earlyCleanup)
  action cleanupFailureStep = scenario(Shared, cleanupAfterMove)

  val Binding = callers.forall(caller => {
    val worker = s.workers.get(caller)
    worker.moved != Absent implies worker.checked == worker.moved
  })

  val Safety = all {
    s.steps <= 8,
    s.published != Absent implies callers.exists(caller => s.workers.get(caller).moved == s.published),
    (s.layout == PrivatePaths) implies Binding,
    callers.forall(caller => {
      val worker = s.workers.get(caller)
      (worker.phase == Replacing or worker.moved != Absent) implies worker.checked == file(caller, true)
    }),
  }
}
