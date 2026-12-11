// A committed snapshot is the authority for restarting an interrupted capture.
// Checkout users acquire the same lease before entering or recovering.
module SbomLockRecovery {
  type Phase = Idle | Saving | Running | Restoring | Retiring | Exited | Ready | VersionUpdated
  type Snapshot = Absent | Partial | Checked | Committed
  type Draft = NoDraft | PrefixDraft | CompleteDraft
  type Lock = Original | Changed | Missing | Prefix | Stamped
  type State = { phase: Phase, snapshot: Snapshot, draft: Draft, live: Lock }

  var s: State
  pure val initial: State = { phase: Idle, snapshot: Absent, draft: NoDraft, live: Original }
  action init = s' = initial

  action begin = all {
    s.phase == Idle,
    s' = { ...s, phase: Saving },
  }

  action save(complete: bool): bool = all {
    s.phase == Saving and s.snapshot.in(Set(Absent, Partial)),
    s' = { ...s, snapshot: if (complete) Checked else Partial },
  }

  action arm = all {
    s.phase == Saving and s.snapshot == Checked,
    s' = { ...s, snapshot: Committed, phase: Running },
  }

  action runCargo(live: Lock, ignoreSnapshot: bool): bool = all {
    s.phase == Running or (ignoreSnapshot and s.phase == Saving),
    live.in(Set(Original, Changed, Missing)),
    s' = { ...s, live: live, phase: if (live == Original) Retiring else Restoring },
  }

  action prepareRestore(complete: bool): bool = all {
    s.phase == Restoring and s.snapshot == Committed,
    s' = { ...s, draft: if (complete) CompleteDraft else PrefixDraft },
  }

  action replaceLock = all {
    s.phase == Restoring and s.snapshot == Committed and s.draft == CompleteDraft,
    s' = { ...s, live: Original, draft: NoDraft, phase: Retiring },
  }

  action retire = all {
    s.phase == Retiring and s.live == Original,
    s' = { ...s, snapshot: Absent, draft: NoDraft, phase: Ready },
  }

  action interrupt = all {
    s.phase.in(Set(Saving, Running, Restoring, Retiring)),
    s' = { ...s, phase: Exited },
  }

  action resume = all {
    s.phase == Exited,
    s' = { ...s, phase: if (s.live == Original) Retiring else Restoring },
  }

  action stamp = all {
    s.phase.in(Set(Idle, Ready)) and s.snapshot == Absent,
    s' = { ...s, live: Stamped, phase: VersionUpdated },
  }

  action step = {
    nondet complete = Bool.oneOf()
    nondet live = Set(Original, Changed, Missing).oneOf()
    any {
      begin, save(complete), arm, runCargo(live, false), prepareRestore(complete),
      replaceLock, retire, interrupt, resume, stamp, s' = s,
    }
  }

  action truncateLiveLock = all {
    s.phase == Restoring,
    s' = { ...s, live: Prefix, phase: Exited },
  }

  action directRestoreStep = match s.phase {
    | Idle => begin
    | Saving => if (s.snapshot == Checked) arm else save(true)
    | Running => runCargo(Changed, false)
    | _ => truncateLiveLock
  }

  action runBeforeSnapshotStep = if (s.phase == Idle) begin else runCargo(Missing, true)

  action recoverMissingLockStep = match s.phase {
    | Idle => begin
    | Saving => if (s.snapshot == Checked) arm else save(true)
    | Running => runCargo(Missing, false)
    | Restoring => if (s.draft == NoDraft) prepareRestore(false)
        else if (s.draft == CompleteDraft) replaceLock
        else prepareRestore(true)
    | Exited => resume
    | Retiring => retire
    | Ready => stamp
    | VersionUpdated => s' = s
  }

  val Safety = all {
    s.live != Prefix,
    s.live.in(Set(Changed, Missing)) implies s.snapshot == Committed,
    s.phase == Running implies s.snapshot == Committed,
    s.live == Stamped implies s.snapshot == Absent and s.phase == VersionUpdated,
  }
}
