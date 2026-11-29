module DiskWriteClaims {
  type Phase = Fresh | Reserved | Started | Unconfirmed | Unused | Finished
  type Operation = Idle | Reserve | Begin | Write | Cancel | Abandon | Complete | Measure
  type Outcome = Ok | OwnedRefused | FilesystemRefused
  type Command = { operation: Operation, id: int, destination: int,
    owned: int, payload: int, refresh: bool }
  type Claim = { phase: Phase, destination: int, owned: int, payload: int, visible: bool }
  type State = { tick: int, command: Command, outcome: Outcome, claims: int -> Claim,
    upperOwned: int, pendingOwned: int, pendingOn: int -> int, freeOn: int -> int,
    visibleOwned: int }

  var s: State

  pure val ids = Set(0, 1, 2, 3)
  pure val destinations = Set(1, 2)
  pure val limit = 13
  pure val floor = 1
  pure val idle = { operation: Idle, id: 0, destination: 1, owned: 0, payload: 0, refresh: false }
  pure val fresh = { phase: Fresh, destination: 1, owned: 0, payload: 0, visible: false }

  action init = s' = { tick: 0, command: idle, outcome: Ok, claims: ids.mapBy(_ => fresh),
    upperOwned: 4, pendingOwned: 0, pendingOn: destinations.mapBy(_ => 0),
    freeOn: destinations.mapBy(_ => 10), visibleOwned: 4 }

  pure def release(state: State, claim: Claim, forgetOthers: bool): State = {
    val remaining = state.pendingOn.get(claim.destination) - claim.payload
    { ...state, pendingOwned: state.pendingOwned - claim.owned,
      pendingOn: state.pendingOn.set(claim.destination, if (forgetOthers) 0 else remaining) }
  }

  pure def reconcile(state: State, forgetOthers: bool): State =
    ids.fold(state, (current, id) => {
      val claim = current.claims.get(id)
      if (claim.phase != Unused) current
      else {
        val released = release(current, claim, forgetOthers and claim.payload > 0)
        { ...released, upperOwned: released.upperOwned - claim.owned,
          claims: released.claims.set(id, fresh) }
      }
    })

  pure def reserve(state: State, command: Command): State = {
    val pending = state.pendingOn.get(command.destination)
    val planned =
      if (command.refresh or state.upperOwned + command.owned >= limit)
        state.visibleOwned + state.pendingOwned + command.owned
      else state.upperOwned + command.owned
    if (planned >= limit) { ...state, outcome: OwnedRefused }
    else if (floor + pending + command.payload >= state.freeOn.get(command.destination))
      { ...state, outcome: FilesystemRefused }
    else {
      val claim = { phase: Reserved, destination: command.destination,
        owned: command.owned, payload: command.payload, visible: false }
      { ...state, claims: state.claims.set(command.id, claim), upperOwned: planned,
        pendingOwned: state.pendingOwned + command.owned,
        pendingOn: state.pendingOn.set(command.destination, pending + command.payload) }
    }
  }

  action apply(command: Command, forgetOthers: bool): bool = {
    val claim = s.claims.get(command.id)
    val recorded = { ...s, tick: s.tick + 1, command: command, outcome: Ok }
    match command.operation {
      | Idle => s' = s
      | Reserve => all {
        claim.phase.in(Set(Fresh, Unused)),
        s' = reserve(reconcile(recorded, forgetOthers), command),
      }
      | Begin => all {
        claim.phase == Reserved,
        s' = { ...recorded, claims: s.claims.set(command.id, { ...claim, phase: Started }) },
      }
      | Write => all {
        claim.phase == Started and not(claim.visible),
        s' = { ...recorded, claims: s.claims.set(command.id, { ...claim, visible: true }),
          visibleOwned: s.visibleOwned + claim.owned,
          freeOn: s.freeOn.set(claim.destination, s.freeOn.get(claim.destination) - claim.payload) },
      }
      | Cancel => all {
        claim.phase == Reserved,
        val phase = if (claim.owned == 0 and claim.payload == 0) Fresh else Unused
        s' = { ...recorded, claims: s.claims.set(command.id, { ...claim, phase: phase }) },
      }
      | Abandon => all {
        claim.phase == Started,
        s' = { ...recorded, claims: s.claims.set(command.id, { ...claim, phase: Unconfirmed }) },
      }
      | Complete => all {
        claim.phase == Started and claim.visible,
        val released = release(recorded, claim, false)
        s' = { ...released, claims: s.claims.set(command.id, { ...claim, phase: Finished }) },
      }
      | Measure => s' = reconcile(recorded, forgetOthers)
    }
  }

  pure def op(operation: Operation, id: int): Command = { ...idle, operation: operation, id: id }
  pure def offer(id: int, destination: int, owned: int, payload: int, refresh: bool): Command =
    { operation: Reserve, id: id, destination: destination, owned: owned, payload: payload,
      refresh: refresh }

  pure val sharedDestination = List(
    offer(0, 1, 2, 5, false), offer(1, 2, 3, 2, false), offer(2, 1, 1, 3, false),
    op(Begin, 1), op(Write, 1), op(Abandon, 1), op(Begin, 2), op(Cancel, 0),
    offer(3, 1, 4, 6, false), offer(3, 2, 4, 3, false),
    op(Cancel, 3), op(Measure, 0), op(Measure, 0))
  pure val multipleCancellations = List(
    offer(0, 1, 3, 0, false), offer(1, 2, 0, 5, false), offer(2, 1, 0, 0, false),
    op(Cancel, 0), op(Cancel, 1), op(Cancel, 2),
    op(Measure, 0), offer(3, 2, 8, 8, false), op(Measure, 0))
  pure val visibilityBeforeCompletion = List(
    offer(0, 1, 3, 4, false), op(Begin, 0), op(Write, 0),
    offer(1, 2, 3, 2, true), op(Complete, 0),
    offer(1, 2, 3, 2, true), offer(2, 1, 0, 5, false))

  action script(commands: List[Command], forgetOthers: bool): bool =
    apply(if (s.tick < commands.length()) commands.nth(s.tick) else idle, forgetOthers)

  action sharedDestinationStep = script(sharedDestination, false)
  action multipleCancellationsStep = script(multipleCancellations, false)
  action visibilityBeforeCompletionStep = script(visibilityBeforeCompletion, false)
  action forgetOtherClaimsStep = script(sharedDestination, true)

  action step = any {
    all {
      nondet id = ids.oneOf()
      nondet destination = destinations.oneOf()
      nondet owned = Set(0, 2, 5).oneOf()
      nondet payload = Set(0, 3, 6).oneOf()
      nondet refresh = Bool.oneOf()
      apply(offer(id, destination, owned, payload, refresh), false)
    },
    all {
      nondet id = ids.oneOf()
      nondet operation = Set(Begin, Write, Cancel, Abandon, Complete, Measure, Idle).oneOf()
      apply(op(operation, id), false)
    },
  }

  pure def charged(claim: Claim): bool =
    claim.phase.in(Set(Reserved, Started, Unused, Unconfirmed))

  val Safety = {
    val claims = ids.filter(id => charged(s.claims.get(id)))
    val finished = ids.filter(id => s.claims.get(id).phase == Finished)
    all {
      s.pendingOwned == claims.fold(0, (total, id) => total + s.claims.get(id).owned),
      destinations.forall(destination => all {
        val onDestination = claims.filter(id => s.claims.get(id).destination == destination)
        s.pendingOn.get(destination) ==
          onDestination.fold(0, (total, id) => total + s.claims.get(id).payload),
        s.freeOn.get(destination) > floor,
      }),
      s.upperOwned >= 4 + s.pendingOwned +
        finished.fold(0, (total, id) => total + s.claims.get(id).owned),
      s.upperOwned < limit,
    }
  }
}
