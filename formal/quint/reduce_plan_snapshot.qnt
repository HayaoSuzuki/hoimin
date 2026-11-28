// The plan name can change while rediscovery checks the captured manifest.
// Snapshot labels stand for the manifest's configuration, sources, candidates and digest.
module ReducePlanSnapshot {
  type Snapshot = Missing | Original | Replacement
  type Phase = Ready | Validating | Checked | Rejected | Prepared
  type Preparation = { phase: Phase, pathSnapshot: Snapshot,
    captured: Snapshot, prepared: Snapshot }

  var s: Preparation

  action init = s' = { phase: Ready, pathSnapshot: Original,
    captured: Missing, prepared: Missing }

  action capture = all {
    s.phase == Ready,
    s' = { ...s, phase: Validating, captured: s.pathSnapshot },
  }

  action change(snapshot: Snapshot): bool = all {
    s.phase == Validating or s.phase == Checked,
    s.pathSnapshot == Original and snapshot != Original,
    s' = { ...s, pathSnapshot: snapshot },
  }

  action validate(accepted: bool): bool = all {
    s.phase == Validating,
    s' = { ...s, phase: if (accepted) Checked else Rejected },
  }

  action prepare(reopen: bool): bool = all {
    s.phase == Checked,
    s' = { ...s, phase: Prepared,
      prepared: if (reopen) s.pathSnapshot else s.captured },
  }

  action step = any {
    capture, change(Missing), change(Replacement), validate(true), validate(false), prepare(false),
  }

  action afterChange(snapshot: Snapshot, reopen: bool): bool =
    if (s.phase == Ready) capture
    else if (s.pathSnapshot == Original and s.phase == Validating) change(snapshot)
    else if (s.phase == Validating) validate(true)
    else prepare(reopen)

  action replacedStep = afterChange(Replacement, false)
  action removedStep = afterChange(Missing, false)
  action reopenStep = afterChange(Replacement, true)

  val Safety = if (s.phase == Prepared)
    s.prepared == s.captured and s.prepared != Missing
    else s.prepared == Missing
}
