// The kernel lease protects a reserved stage in a stable destination parent.
// Publication is modeled separately by PyPIDirectoryPublication.
module PyPIStageReclamation {
  type Writer = A | B
  type Owner = NoWriter | Holds(Writer)
  type Phase = Idle | Reclaiming | Preparing | Copying | Cleaning
  type Stage = Absent | Empty | Marked | Draft | Unrecognized
  type State = { phase: Phase, owner: Owner, stage: Stage, published: bool, foreign: bool }

  var s: State
  pure val writers = Set(A, B)

  action init = s' = { phase: Idle, owner: NoWriter, stage: Absent, published: false, foreign: false }

  action foreignStage = all {
    s.phase == Idle and s.stage == Absent,
    s' = { ...s, stage: Unrecognized, foreign: true },
  }

  action acquire(writer: Writer): bool = all {
    s.owner == NoWriter,
    s' = { ...s, phase: Reclaiming, owner: Holds(writer) },
  }

  def canDiscard(writer: Writer): bool = all {
    s.owner == Holds(writer),
    s.phase.in(Set(Reclaiming, Cleaning)),
    s.stage.in(Set(Draft, Marked, Empty)),
  }

  action discard(writer: Writer, skipLease: bool): bool = all {
    canDiscard(writer) or skipLease,
    s' = { ...s, stage: match s.stage {
      | Draft => Marked
      | Marked => Empty
      | _ => Absent
    } },
  }

  action reserve(writer: Writer): bool = all {
    s.owner == Holds(writer) and s.phase == Reclaiming,
    s.stage == Absent and not(s.published),
    s' = { ...s, phase: Preparing, stage: Empty },
  }

  action mark(writer: Writer): bool = all {
    s.owner == Holds(writer) and s.phase == Preparing and s.stage == Empty,
    s' = { ...s, stage: Marked },
  }

  action copy(writer: Writer): bool = all {
    s.owner == Holds(writer) and s.phase == Preparing and s.stage == Marked,
    s' = { ...s, phase: Copying, stage: Draft },
  }

  action publish(writer: Writer): bool = all {
    s.owner == Holds(writer) and s.phase == Copying and not(s.published),
    s' = { ...s, phase: Cleaning, stage: Marked, published: true },
  }

  action finish(writer: Writer): bool = all {
    s.owner == Holds(writer) and s.stage == Absent,
    s' = { ...s, phase: Idle, owner: NoWriter },
  }

  action interrupt(writer: Writer): bool = all {
    s.owner == Holds(writer),
    s' = { ...s, phase: Idle, owner: NoWriter },
  }

  action step = {
    nondet writer = writers.oneOf()
    any {
      foreignStage, acquire(writer), discard(writer, false), reserve(writer), mark(writer),
      copy(writer), publish(writer), finish(writer), interrupt(writer), s' = s,
    }
  }

  action reclaimAfterPublicationStep = match s.phase {
    | Idle => if (s.published and s.stage == Absent) s' = s else acquire(if (s.published) B else A)
    | Reclaiming => if (s.published) {
        if (s.stage == Absent) finish(B) else discard(B, false)
      } else reserve(A)
    | Preparing => if (s.stage == Empty) mark(A) else copy(A)
    | Copying => publish(A)
    | Cleaning => interrupt(A)
  }

  action reclaimsWithoutLeaseStep =
    if (s.phase == Copying) discard(B, true) else reclaimAfterPublicationStep

  val Safety = all {
    (s.phase == Idle) iff s.owner == NoWriter,
    (s.stage == Unrecognized) iff s.foreign,
    (s.phase == Copying) implies s.stage == Draft,
  }
}
