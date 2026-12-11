// A parent lease owns the marked stage. Reclaiming an existing draft also
// requires the draft's lease, which checksum operations can hold independently.
module ReleaseAssemblyRecovery {
  type Writer = A | B
  type Owner = Free | Held(Writer)
  type Phase = Idle | Reclaiming | Preparing | Cleaning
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
    s.owner == Free and s.stage == Absent,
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

  action step = {
    nondet writer = Set(A, B).oneOf()
    nondet busy = Bool.oneOf()
    any {
      acquire(writer), setDraftBusy(busy), unrecognizedStage, reclaim(writer), reserve(writer),
      prepare(writer, Empty, Marked), prepare(writer, Marked, Partial),
      prepare(writer, Partial, ChecksumDraft), prepare(writer, ChecksumDraft, Ready),
      occupy, install(writer, false), interrupt(writer), s' = s,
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
    | Cleaning => if (s.stage == Absent) s' = s else reclaim(A)
  }

  action refusesContenderStep = lateContenderStep(false)
  action replacesEmptyDestinationStep = lateContenderStep(true)

  val Safety = all {
    s.output == s.firstOutput,
    (s.stage == Unrecognized) iff s.foreign,
    s.draftBusy implies s.stage.in(Set(Partial, ChecksumDraft, Ready)),
    (s.owner == Free) iff (s.phase == Idle),
  }
}
