module ReduceFinalizationStop {
  type Phase = Initial | Finalizing | Drained | Closed
  type Stop = NoStop | Capacity | Cancelled | DrainFailed | CleanupFailed
  type Input = { stop: Stop, drainFailed: bool, cleanupFailed: bool }
  type State = { phase: Phase, input: Input, primary: Stop, secondary: List[Stop] }
  var s: State

  pure val successful = { stop: NoStop, drainFailed: false, cleanupFailed: false }
  action init = s' = { phase: Initial, input: successful, primary: NoStop, secondary: List() }

  pure def record(state: State, failure: Stop, overwrite: bool): State =
    if (failure == NoStop) state
    else if (state.primary == NoStop or overwrite) { ...state, primary: failure }
    else { ...state, secondary: state.secondary.append(failure) }

  action scenario(input: Input, overwrite: bool): bool = match s.phase {
    | Initial => s' = { ...s, phase: Finalizing, input: input, primary: input.stop }
    | Finalizing => s' = record({ ...s, phase: Drained }, if (s.input.drainFailed) DrainFailed else NoStop, overwrite)
    | Drained => s' = record({ ...s, phase: Closed }, if (s.input.cleanupFailed) CleanupFailed else NoStop, overwrite)
    | _ => all { s.phase == Initial, s' = s }
  }

  action capacityAndDrainStep = scenario({ ...successful, stop: Capacity, drainFailed: true }, false)
  action cancelAndCleanupStep = scenario({ ...successful, stop: Cancelled, cleanupFailed: true }, false)
  action firstDrainStep = scenario({ ...successful, drainFailed: true }, false)
  action firstCleanupStep = scenario({ ...successful, cleanupFailed: true }, false)
  action bothFailStep = scenario({ ...successful, drainFailed: true, cleanupFailed: true }, false)
  action successStep = scenario(successful, false)
  action losesStopStep = scenario({ ...successful, stop: Capacity, drainFailed: true }, true)

  action step = {
    nondet stop = Set(NoStop, Capacity, Cancelled).oneOf()
    nondet drain = Set(false, true).oneOf()
    nondet cleanup = Set(false, true).oneOf()
    scenario({ stop: stop, drainFailed: drain, cleanupFailed: cleanup }, false)
  }

  val expected = List(s.input.stop, if (s.input.drainFailed) DrainFailed else NoStop,
    if (s.input.cleanupFailed) CleanupFailed else NoStop).select(stop => stop != NoStop)
  val recorded = List(s.primary).select(stop => stop != NoStop).concat(s.secondary)
  val Safety = all {
    s.input.stop != NoStop implies s.primary == s.input.stop,
    s.phase == Closed implies recorded == expected,
  }
}
