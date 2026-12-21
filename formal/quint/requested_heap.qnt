// Two threads each allocate and release once in any order. The thread
// under test requests one unit and a concurrent thread requests two.
// Lean covers arbitrary request sizes, signed deltas and longer histories.
module RequestedHeap {
  type Phase = Idle | Live | Freed
  type Window = { owner: Phase, other: Phase, live: int, peak: int, calls: int }
  var s: Window

  action init = s' = { owner: Idle, other: Idle, live: 0, peak: 0, calls: 0 }

  pure def advance(phase: Phase): Phase = if (phase == Idle) Live else Freed

  pure def record(w: Window, phase: Phase, amount: int): Window = {
    val delta = if (phase == Idle) amount else -amount
    val live = w.live + delta
    { ...w, live: live, peak: if (live > w.peak) live else w.peak,
      calls: if (phase == Idle) w.calls + 1 else w.calls }
  }

  action ownerEvent = all {
    s.owner != Freed,
    s' = record({ ...s, owner: advance(s.owner) }, s.owner, 1),
  }
  action otherEvent(shared: bool): bool = all {
    s.other != Freed,
    val updated = { ...s, other: advance(s.other) }
    s' = if (shared) record(updated, s.other, 2) else updated,
  }

  action step = any {
    ownerEvent, otherEvent(false),
    all { s.owner == Freed and s.other == Freed, s' = s },
  }
  action processWideStep = otherEvent(true)
  val Safety = all {
    s.live == (if (s.owner == Live) 1 else 0),
    s.calls == (if (s.owner == Idle) 0 else 1),
    s.peak == s.calls,
  }
  val overlap = s.owner == Live and s.other == Live
  val released = s.owner == Freed and s.other == Freed
}
