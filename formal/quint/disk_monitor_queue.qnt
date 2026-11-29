module DiskMonitorQueue {
  type Command = Idle | Request(int) | Cancel(int) | Dispatch | Finish(bool) | Stop
  type Queued = Sample(int) | Halt
  type Reply = New | Waiting | Canceled | Healthy | DiskStopped | Abandoned | Unavailable
  type State = { tick: int, command: Command, replies: int -> Reply, queue: List[Queued],
    active: int, starts: Set[int], earlyCancellations: Set[int], samples: int,
    publishedStop: bool, denied: Set[int], stopQueued: bool, exited: bool }

  var s: State

  pure val ids = Set(0, 1, 2)
  pure val none = -1

  action init = s' = { tick: 0, command: Idle, replies: ids.mapBy(_ => New), queue: List(),
    active: none, starts: Set(), earlyCancellations: Set(), samples: 0, publishedStop: false,
    denied: Set(), stopQueued: false, exited: false }

  pure def dispatch(state: State, scanCanceled: bool): State = {
    val remaining = state.queue.tail()
    match state.queue.head() {
      | Sample(id) =>
        if (state.replies.get(id) == Canceled and not(scanCanceled)) { ...state, queue: remaining }
        else { ...state, queue: remaining, active: id, starts: state.starts.union(Set(id)) }
      | Halt =>
        { ...state, queue: List(), exited: true, replies: ids.mapBy(id =>
          if (state.replies.get(id) == Waiting) Abandoned else state.replies.get(id)) }
    }
  }

  pure def finish(state: State, healthy: bool): State = {
    val id = state.active
    val published = state.publishedStop or not(healthy)
    val reply = if (published) DiskStopped else Healthy
    { ...state, active: none, samples: state.samples + 1, publishedStop: published,
      denied: if (healthy) state.denied else state.denied.union(Set(id)),
      replies: if (state.replies.get(id) == Canceled) state.replies
        else state.replies.set(id, reply) }
  }

  action apply(command: Command, scanCanceled: bool): bool = {
    val recorded = { ...s, tick: s.tick + 1, command: command }
    match command {
      | Idle => s' = s
      | Request(id) => all {
        s.replies.get(id) == New,
        s' = if (s.exited) { ...recorded, replies: s.replies.set(id, Unavailable) }
          else { ...recorded, queue: s.queue.append(Sample(id)), replies: s.replies.set(id, Waiting) },
      }
      | Cancel(id) => all {
        s.replies.get(id) == Waiting,
        s' = { ...recorded, replies: s.replies.set(id, Canceled),
          earlyCancellations: if (s.starts.contains(id)) s.earlyCancellations
            else s.earlyCancellations.union(Set(id)) },
      }
      | Dispatch => all {
        not(s.exited) and s.active == none and s.queue.length() > 0,
        s' = dispatch(recorded, scanCanceled),
      }
      | Finish(healthy) => all {
        s.active != none,
        s' = finish(recorded, healthy),
      }
      | Stop => all {
        not(s.stopQueued),
        s' = { ...recorded, stopQueued: true, queue: s.queue.append(Halt) },
      }
    }
  }

  pure val cancelQueued = List(Request(0), Dispatch, Request(1), Cancel(1), Stop,
    Finish(true), Dispatch, Dispatch)
  pure val cancelActive = List(Request(0), Dispatch, Cancel(0), Request(1), Stop,
    Finish(false), Dispatch, Finish(true), Dispatch)
  pure val afterStop = List(Request(0), Dispatch, Stop, Request(1),
    Finish(true), Dispatch, Request(2))

  action script(commands: List[Command], scanCanceled: bool): bool =
    apply(if (s.tick < commands.length()) commands.nth(s.tick) else Idle, scanCanceled)

  action cancelQueuedStep = script(cancelQueued, false)
  action cancelActiveStep = script(cancelActive, false)
  action requestAfterStopStep = script(afterStop, false)
  action scanCanceledStep = script(cancelQueued, true)

  action step = {
    nondet id = ids.oneOf()
    nondet command = Set(Request(id), Cancel(id), Dispatch, Finish(false), Finish(true), Stop, Idle).oneOf()
    apply(command, false)
  }

  val Safety = all {
    s.starts.intersect(s.earlyCancellations).size() == 0,
    s.publishedStop == (s.denied.size() > 0),
    s.samples + (if (s.active == none) 0 else 1) == s.starts.size(),
    s.exited implies (s.stopQueued and s.active == none and s.queue.length() == 0 and
      ids.forall(id => s.replies.get(id) != Waiting)),
    ids.forall(id => s.replies.get(id) == DiskStopped implies s.publishedStop),
  }
}
