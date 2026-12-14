// A parent lease owns the marked stage. Reclaiming an existing draft also
// requires the draft's lease, which checksum operations can hold independently.
module ReleaseAssemblyRecovery {
  type Writer = A | B
  type Owner = Free | Held(Writer)
  type Phase = Idle | Reclaiming | Preparing | Cleaning
    | CleanupFailed | RecoveryFailed | DestinationExists | Published
  type Stage = Absent | Empty | Marked | Partial | ChecksumDraft | Ready | Unrecognized
  type Output = Missing | Contender | Installed
  type State = { owner: Owner, phase: Phase, stage: Stage, draftBusy: bool,
    output: Output, firstOutput: Output, foreign: bool }

  var s: State
  action init = s' = { owner: Free, phase: Idle, stage: Absent, draftBusy: false,
    output: Missing, firstOutput: Missing, foreign: false }

  action acquire(writer: Writer): bool = all {
    s.owner == Free,
    s' = { ...s, owner: Held(writer), phase: Reclaiming },
  }

  action setDraftBusy(busy: bool): bool = all {
    s.draftBusy != busy,
    if (busy) s.owner == Free and s.stage.in(Set(Partial, ChecksumDraft, Ready)) else true,
    s' = { ...s, draftBusy: busy },
  }

  action unrecognizedStage = all {
    s.phase == Idle and s.stage == Absent,
    s' = { ...s, stage: Unrecognized, foreign: true },
  }

  action reclaim(writer: Writer): bool = all {
    s.owner == Held(writer) and s.phase.in(Set(Reclaiming, Cleaning)),
    not(s.draftBusy) and not(s.stage.in(Set(Absent, Unrecognized))),
    s' = { ...s, stage: match s.stage {
      | ChecksumDraft => Partial
      | Ready => Partial
      | Partial => Marked
      | Marked => Empty
      | _ => Absent
    } },
  }

  action reserve(writer: Writer): bool = all {
    s.owner == Held(writer) and s.phase == Reclaiming,
    s.stage == Absent and s.output == Missing,
    s' = { ...s, phase: Preparing, stage: Empty },
  }

  action prepare(writer: Writer, before: Stage, after: Stage): bool = all {
    s.owner == Held(writer) and s.phase == Preparing and s.stage == before,
    s' = { ...s, stage: after },
  }

  action occupy = all {
    s.output == Missing,
    s' = { ...s, output: Contender, firstOutput: Contender },
  }

  action install(writer: Writer, overwrite: bool): bool = all {
    s.owner == Held(writer) and s.phase == Preparing and s.stage == Ready,
    val installed = s.output == Missing or overwrite
    s' = { ...s, phase: Cleaning, stage: if (installed) Marked else Ready,
      output: if (installed) Installed else s.output,
      firstOutput: if (s.output == Missing) Installed else s.firstOutput },
  }

  action interrupt(writer: Writer): bool = all {
    s.owner == Held(writer),
    s' = { ...s, owner: Free, phase: Idle },
  }

  // A failure in finally is reported even if the rename already installed
  // the draft. The next lease holder can encounter the same failure.
  action failCleanup(writer: Writer): bool = all {
    s.owner == Held(writer) and s.phase.in(Set(Cleaning, Reclaiming)),
    not(s.draftBusy) and not(s.stage.in(Set(Absent, Unrecognized))),
    s' = { ...s, owner: Free, phase: if (s.phase == Cleaning) CleanupFailed else RecoveryFailed },
  }

  action finishCleanup(writer: Writer): bool = all {
    s.owner == Held(writer) and s.phase == Cleaning and s.stage == Absent,
    s' = { ...s, owner: Free, phase: if (s.output == Installed) Published else DestinationExists },
  }

  action reportOccupied(writer: Writer, checkStage: bool): bool = all {
    s.owner == Held(writer) and s.phase == Reclaiming,
    s.output != Missing and (not(checkStage) or s.stage == Absent),
    s' = { ...s, owner: Free, phase: DestinationExists },
  }

  action step = {
    nondet writer = Set(A, B).oneOf()
    nondet busy = Bool.oneOf()
    any {
      acquire(writer), setDraftBusy(busy), unrecognizedStage, reclaim(writer), reserve(writer),
      prepare(writer, Empty, Marked), prepare(writer, Marked, Partial),
      prepare(writer, Partial, ChecksumDraft), prepare(writer, ChecksumDraft, Ready),
      occupy, install(writer, false), interrupt(writer), failCleanup(writer),
      finishCleanup(writer), reportOccupied(writer, true), s' = s,
    }
  }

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
    (s.owner == Free) iff s.phase.in(Set(Idle, CleanupFailed, RecoveryFailed, DestinationExists, Published)),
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
