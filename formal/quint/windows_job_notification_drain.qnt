module WindowsJobNotificationDrain {
  type Scope = Registry | Admission | Root
  type Packet = ExitNotice | LimitNotice | OtherNotice | QueueEmpty | ReadError
  type Outcome = Unprepared | Pending | Complete | Deferred | TimedOut | ReadFailed
  type State = { scope: Scope, budget: int, script: List[Packet], reads: int,
    handled: List[Packet], outcome: Outcome }
  var s: State

  pure val occupied = [OtherNotice, LimitNotice, ExitNotice, QueueEmpty]
  pure val ready = [LimitNotice, QueueEmpty]
  pure val failure = [ExitNotice, ReadError, QueueEmpty]

  action init = s' = { scope: Registry, budget: 0, script: [], reads: 0,
    handled: [], outcome: Unprepared }

  action prepare(scope: Scope, budget: int, script: List[Packet]): bool = all {
    s.outcome == Unprepared,
    s' = { ...s, scope: scope, budget: budget, script: script, outcome: Pending },
  }

  pure def receive(current: State, packet: Packet): State = {
    val read = { ...current, reads: current.reads + 1 }
    match packet {
      | QueueEmpty => { ...read, outcome: Complete }
      | ReadError => { ...read, outcome: ReadFailed }
      | _ => { ...read, handled: read.handled.append(packet) }
    }
  }

  action advance(legacy: bool): bool = all {
    s.outcome == Pending,
    s.reads < s.script.length(),
    s' = if (s.reads >= s.budget and not(legacy)) {
        ...s, outcome: if (s.scope == Registry) Deferred else TimedOut,
      }
      else receive(s, s.script.nth(s.reads)),
  }

  action scenario(scope: Scope, budget: int, script: List[Packet], legacy: bool): bool =
    if (s.outcome == Unprepared) prepare(scope, budget, script)
    else if (s.outcome == Pending) advance(legacy)
    else s' = s

  action busyRegistryStep = scenario(Registry, 2, occupied, false)
  action busyAdmissionStep = scenario(Admission, 2, occupied, false)
  action busyRootStep = scenario(Root, 2, occupied, false)
  action zeroBudgetStep = scenario(Root, 0, ready, false)
  action emptyAtLimitStep = scenario(Root, 2, ready, false)
  action errorAtLimitStep = scenario(Registry, 2, failure, false)
  action errorBeyondLimitStep = scenario(Registry, 1, failure, false)
  action legacyStep = scenario(Root, 2, occupied, true)

  action step = any {
    all {
      nondet scope = Set(Registry, Root).oneOf()
      nondet budget = Set(0, 1, 2, 3, 4).oneOf()
      nondet script = Set(occupied, ready, failure).oneOf()
      prepare(scope, budget, script),
    },
    advance(false),
  }

  val Safety = all {
    s.reads <= s.budget,
    s.handled == s.script.slice(0, s.reads - (if (s.outcome.in(Set(Complete, ReadFailed))) 1 else 0)),
    s.outcome == Complete implies s.script.nth(s.reads - 1) == QueueEmpty,
    s.outcome == ReadFailed implies s.script.nth(s.reads - 1) == ReadError,
    s.outcome == Deferred implies s.scope == Registry and s.reads == s.budget,
    s.outcome == TimedOut implies s.scope != Registry and s.reads == s.budget,
  }
}
