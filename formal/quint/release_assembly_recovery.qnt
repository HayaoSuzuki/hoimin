// A parent lease owns the marked stage. Reclaiming an existing draft also
// requires the draft's lease, which checksum operations can hold independently.
module ReleaseAssemblyRecovery {
  type Writer = A | B
  type Owner = Free | Held(Writer)
  type Phase = Idle | Reclaiming | Preparing | Cleaning
    | CleanupFailed | RecoveryFailed | DraftLocked | ForeignStage | DestinationExists | Published
  type Stage = Absent | Empty | Marked | Partial | ChecksumDraft | Ready | Unrecognized
  type Output = Missing | Contender | Installed
  type State = { owner: Owner, phase: Phase, stage: Stage, draftBusy: bool,
    output: Output, firstOutput: Output, foreign: bool }

  var s: State
  action init = s' = { owner: Free, phase: Idle, stage: Absent, draftBusy: false,
    output: Missing, firstOutput: Missing, foreign: false }

  // Each operation returns its input when disabled. The free schedule
  // already permits stuttering. Scripted schedules require a real change.
  pure def acquired(t: State, writer: Writer): State =
    if (t.owner == Free) { ...t, owner: Held(writer), phase: Reclaiming } else t

  pure def draftLease(t: State, busy: bool): State =
    if (not(busy) or (t.owner == Free and t.stage.in(Set(Partial, ChecksumDraft, Ready))))
      { ...t, draftBusy: busy } else t

  pure def withForeignStage(t: State): State =
    if (t.phase == Idle and t.stage == Absent) { ...t, stage: Unrecognized, foreign: true } else t

  pure def reclaimable(t: State, writer: Writer): bool = all {
    t.owner == Held(writer) and t.phase.in(Set(Reclaiming, Cleaning)),
    not(t.draftBusy) and not(t.stage.in(Set(Absent, Unrecognized))),
  }

  pure def reclaimed(t: State, writer: Writer): State =
    if (reclaimable(t, writer)) { ...t, stage: match t.stage {
      | ChecksumDraft => Partial
      | Ready => Partial
      | Partial => Marked
      | Marked => Empty
      | _ => Absent
    } } else t

  pure def reserved(t: State, writer: Writer): State =
    if (t.owner == Held(writer) and t.phase == Reclaiming and
        t.stage == Absent and t.output == Missing)
      { ...t, phase: Preparing, stage: Empty } else t

  pure def prepared(t: State, writer: Writer, before: Stage, after: Stage): State =
    if (t.owner == Held(writer) and t.phase == Preparing and t.stage == before)
      { ...t, stage: after } else t

  pure def occupied(t: State): State =
    if (t.output == Missing) { ...t, output: Contender, firstOutput: Contender } else t

  pure def afterInstall(t: State, writer: Writer, overwrite: bool): State = {
    val won = t.output == Missing or overwrite
    if (t.owner == Held(writer) and t.phase == Preparing and t.stage == Ready)
      { ...t, phase: Cleaning, stage: if (won) Marked else Ready,
        output: if (won) Installed else t.output,
        firstOutput: if (t.output == Missing) Installed else t.firstOutput }
    else t
  }

  pure def interrupted(t: State, writer: Writer): State =
    if (t.owner == Held(writer)) { ...t, owner: Free, phase: Idle } else t

  // A failure in finally is reported even if the rename already installed
  // the draft. The next lease holder can encounter the same failure.
  pure def failedCleanup(t: State, writer: Writer): State =
    if (reclaimable(t, writer))
      { ...t, owner: Free, phase: if (t.phase == Cleaning) CleanupFailed else RecoveryFailed }
    else t

  pure def finishedCleanup(t: State, writer: Writer): State =
    if (t.owner == Held(writer) and t.phase == Cleaning and t.stage == Absent)
      { ...t, owner: Free, phase: if (t.output == Installed) Published else DestinationExists }
    else t

  pure def reportedOccupied(t: State, writer: Writer, checkStage: bool): State =
    if (t.owner == Held(writer) and t.phase == Reclaiming and
        t.output != Missing and (not(checkStage) or t.stage == Absent))
      { ...t, owner: Free, phase: DestinationExists } else t

  // A failed nonblocking draft lock or an unknown inventory aborts this
  // attempt and releases the parent lease before checking the destination.
  pure def refused(t: State, writer: Writer): State =
    if (t.owner != Held(writer) or t.phase != Reclaiming) t
    else if (t.stage == Unrecognized) { ...t, owner: Free, phase: ForeignStage }
    else if (t.draftBusy) { ...t, owner: Free, phase: DraftLocked }
    else t

  pure def writerSteps(t: State, w: Writer): Set[State] = Set(
    acquired(t, w), reclaimed(t, w), reserved(t, w),
    prepared(t, w, Empty, Marked), prepared(t, w, Marked, Partial),
    prepared(t, w, Partial, ChecksumDraft), prepared(t, w, ChecksumDraft, Ready),
    afterInstall(t, w, false), interrupted(t, w), failedCleanup(t, w),
    finishedCleanup(t, w), reportedOccupied(t, w, true), refused(t, w)
  )

  pure def successors(t: State): Set[State] =
    writerSteps(t, A).union(writerSteps(t, B)).union(Set(
      t, draftLease(t, true), draftLease(t, false), withForeignStage(t), occupied(t)
    ))

  action step = {
    nondet target = successors(s).oneOf()
    s' = target
  }

  action change(target: State): bool = all { target != s, s' = target }
  action acquire(writer: Writer): bool = change(acquired(s, writer))
  action setDraftBusy(busy: bool): bool = change(draftLease(s, busy))
  action reclaim(writer: Writer): bool = change(reclaimed(s, writer))
  action reserve(writer: Writer): bool = change(reserved(s, writer))
  action prepare(writer: Writer, before: Stage, after: Stage): bool =
    change(prepared(s, writer, before, after))
  action occupy = change(occupied(s))
  action install(writer: Writer, overwrite: bool): bool = change(afterInstall(s, writer, overwrite))
  action interrupt(writer: Writer): bool = change(interrupted(s, writer))
  action refuse(writer: Writer): bool = change(refused(s, writer))
  action failCleanup(writer: Writer): bool = change(failedCleanup(s, writer))
  action finishCleanup(writer: Writer): bool = change(finishedCleanup(s, writer))
  action reportOccupied(writer: Writer, checkStage: bool): bool =
    change(reportedOccupied(s, writer, checkStage))

  action lateContenderStep(overwrite: bool): bool = match s.phase {
    | Idle => acquire(A)
    | Reclaiming => reserve(A)
    | Preparing => match s.stage {
      | Empty => prepare(A, Empty, Marked)
      | Marked => prepare(A, Marked, Partial)
      | Partial => prepare(A, Partial, ChecksumDraft)
      | ChecksumDraft => prepare(A, ChecksumDraft, Ready)
      | Ready => if (s.output == Missing) occupy else install(A, overwrite)
      | _ => s' = s
    }
    | Cleaning => if (s.stage == Absent) finishCleanup(A) else reclaim(A)
    | _ => s' = s
  }

  action refusesContenderStep = lateContenderStep(false)
  action replacesEmptyDestinationStep = lateContenderStep(true)

  // Fail the first cleanup operation. B must reclaim everything left by
  // A before checking whether the output name is available.
  action cleanupRetry(contender: bool): bool = match s.phase {
    | Preparing => if (s.stage == Ready and not(contender)) install(A, false)
      else refusesContenderStep
    | Cleaning => failCleanup(A)
    | CleanupFailed => acquire(B)
    | Reclaiming => if (s.owner == Held(A)) reserve(A)
      else if (s.stage == Absent) reportOccupied(B, true) else reclaim(B)
    | DestinationExists => s' = s
    | _ => refusesContenderStep
  }

  action installedRetryStep = cleanupRetry(false)
  action collisionRetryStep = cleanupRetry(true)

  // B removes the marker but fails to remove the empty stage. A must
  // finish B's recovery before reporting its own earlier installation.
  action recoveryFailureStep = match s.phase {
    | Reclaiming => if (s.owner == Held(B) and s.stage == Empty) failCleanup(B)
        else if (s.owner == Held(A) and s.output == Installed)
          (if (s.stage == Empty) reclaim(A) else reportOccupied(A, true))
        else installedRetryStep
    | RecoveryFailed => acquire(A)
    | _ => installedRetryStep
  }

  action successfulPublicationStep =
    if (s.phase == Preparing and s.stage == Ready) install(A, false)
    else refusesContenderStep

  // A exits during checksum generation. B holds the parent lease while
  // the separate draft lease is released, then reclaims and starts over.
  action busyRetryStep = match s.phase {
    | Idle => if (s.stage == Absent) acquire(A)
      else if (s.draftBusy) acquire(B) else setDraftBusy(true)
    | Preparing => if (s.owner == Held(B)) s' = s
      else if (s.stage == ChecksumDraft) interrupt(A) else refusesContenderStep
    | Reclaiming => if (s.owner == Held(A)) reserve(A)
      else if (s.draftBusy) setDraftBusy(false)
      else if (s.stage == Absent) reserve(B) else reclaim(B)
    | _ => s' = s
  }

  // Unlike busyRetryStep, B observes the lock before it is released.
  // A competing destination must remain hidden until recovery succeeds.
  action lockedRetryStep = match s.phase {
    | Preparing => if (s.stage == Partial) interrupt(A) else busyRetryStep
    | Reclaiming => if (s.draftBusy) {
        if (s.output == Missing) occupy else refuse(B)
      } else if (s.output == Contender and s.stage == Absent) reportOccupied(B, true)
      else busyRetryStep
    | DraftLocked => if (s.draftBusy) setDraftBusy(false) else acquire(B)
    | _ => busyRetryStep
  }

  // Keep the full step relation after a successful preparation. In a
  // free schedule, another writer often occupies the destination earlier.
  action preparedStep = match s.phase {
    | Idle => if (s.stage == Absent and s.output == Missing) acquire(A) else step
    | Reclaiming => if (s.owner == Held(A) and s.stage == Absent and s.output == Missing)
        reserve(A) else step
    | Preparing => if (s.owner == Held(A) and s.stage != Ready) refusesContenderStep else step
    | _ => step
  }

  val failedAfterInstall = s.phase == CleanupFailed and s.output == Installed
  val failedAfterCollision = s.phase == CleanupFailed and s.output == Contender
  val rejectedAfterCleanup = s.phase == DestinationExists and s.stage == Absent

  val Safety = all {
    s.output == s.firstOutput,
    (s.stage == Unrecognized) iff s.foreign,
    s.draftBusy implies s.stage.in(Set(Partial, ChecksumDraft, Ready)),
    (s.owner == Free) iff s.phase.in(Set(Idle, CleanupFailed, RecoveryFailed, DraftLocked,
      ForeignStage, DestinationExists, Published)),
    s.phase == DraftLocked implies s.stage.in(Set(Partial, ChecksumDraft, Ready)),
    s.phase == ForeignStage implies s.stage == Unrecognized,
    s.phase == Preparing implies (not(s.draftBusy) and s.output != Installed),
    s.phase == Cleaning implies s.output != Missing,
    (s.phase == Cleaning and s.output == Installed) implies s.stage.in(Set(Marked, Empty, Absent)),
    s.phase.in(Set(CleanupFailed, RecoveryFailed)) implies not(s.stage.in(Set(Absent, Unrecognized))),
    s.phase == CleanupFailed implies s.output != Missing,
    failedAfterInstall implies s.stage.in(Set(Marked, Empty)),
    s.phase == Published implies (s.output == Installed and s.stage == Absent),
    s.phase == DestinationExists implies (s.output != Missing and s.stage == Absent),
  }
}
