// A renderer or integrity check owns no output publication capability.
module ReduceFinalReadWait {
  type Waiter = Waiting | Dropped | Accepted
  type Worker = Queued | Active | Ready | Stopped
  type State = { waiter: Waiter, worker: Worker, advancedAfterDrop: bool }

  var s: State

  action init = s' = { waiter: Waiting, worker: Queued, advancedAfterDrop: false }

  action begin = all {
    s.waiter == Waiting,
    s.worker == Queued,
    s' = { ...s, worker: Active },
  }

  action abandon = all {
    s.waiter == Waiting,
    s' = { ...s, waiter: Dropped },
  }

  action checkpoint(ignoresDrop: bool): bool = all {
    s.waiter == Dropped,
    s.worker == Queued or s.worker == Active,
    s' = if (ignoresDrop) { ...s, advancedAfterDrop: true }
         else { ...s, worker: Stopped },
  }

  // Work past its last checkpoint may finish even if its result has no waiter.
  action complete = all {
    s.worker == Active,
    s' = { ...s, worker: Ready },
  }

  action accept = all {
    s.waiter == Waiting,
    s.worker == Ready,
    s' = { ...s, waiter: Accepted },
  }

  action step = any { begin, abandon, checkpoint(false), complete, accept }

  action queuedStep =
    if (s.waiter == Waiting) abandon
    else if (s.worker == Queued) checkpoint(false)
    else s' = s

  action held(ignoresDrop: bool): bool =
    if (s.worker == Queued) begin
    else if (s.waiter == Waiting) abandon
    else if (s.worker == Active) checkpoint(ignoresDrop)
    else s' = s

  action heldStep = held(false)
  action keepsWorkingStep = held(true)

  val Safety = all {
    not(s.advancedAfterDrop),
    s.waiter == Accepted implies s.worker == Ready,
    s.worker == Stopped implies s.waiter == Dropped,
  }
}
