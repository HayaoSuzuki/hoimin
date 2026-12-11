// Artifact operations share a directory lease. SBOM writers have one lease per
// report/asset pair. POSIX waiters can open a stage before its owner removes it.
module ReleaseDirectoryLease {
  type Writer = A | B
  type Key = Inventory | Primary | Secondary
  type Target = { key: Key, generation: int }
  type Claim = Idle | Opened(Target) | Entered(Target)
  type Strategy = Physical | SplitTemporary | UncheckedGeneration
  type State = { generations: Key -> int, claims: Writer -> Claim }

  var s: State
  pure val writers = Set(A, B)
  pure val leaseKeys = Set(Inventory, Primary, Secondary)

  action init = s' = { generations: leaseKeys.mapBy(_ => 0), claims: writers.mapBy(_ => Idle) }

  def current(target: Target): bool = target.generation == s.generations.get(target.key)

  def vacant(target: Target): bool =
    writers.forall(writer => s.claims.get(writer) != Entered(target))

  def mayEnter(target: Target, strategy: Strategy): bool =
    (strategy == SplitTemporary or vacant(target)) and
      (strategy == UncheckedGeneration or current(target))

  action change(writer: Writer, claim: Claim): bool =
    s' = { ...s, claims: s.claims.put(writer, claim) }

  action open(writer: Writer, key: Key): bool = all {
    s.claims.get(writer) == Idle,
    change(writer, Opened({ key: key, generation: s.generations.get(key) })),
  }

  action enter(writer: Writer, strategy: Strategy): bool =
    match s.claims.get(writer) {
      | Opened(target) => all { mayEnter(target, strategy), change(writer, Entered(target)) }
      | _ => all { false, s' = s }
    }

  action retry(writer: Writer): bool =
    match s.claims.get(writer) {
      | Opened(target) => all { not(current(target)), change(writer, Idle) }
      | _ => all { false, s' = s }
    }

  action finish(writer: Writer, removeStage: bool): bool =
    match s.claims.get(writer) {
      | Entered(target) => if (removeStage) all {
          target.key != Inventory and target.generation == 0,
          s' = { generations: s.generations.put(target.key, 1), claims: s.claims.put(writer, Idle) },
        } else change(writer, Idle)
      | _ => all { false, s' = s }
    }

  action step = {
    nondet writer = writers.oneOf()
    nondet key = leaseKeys.oneOf()
    nondet removeStage = Bool.oneOf()
    any {
      open(writer, key), enter(writer, Physical), retry(writer),
      finish(writer, removeStage), s' = s,
    }
  }

  action splitTemporaryStep =
    if (s.claims.get(A) == Idle) open(A, Inventory)
    else if (s.claims.get(B) == Idle) open(B, Inventory)
    else if (s.claims.get(A) == Opened({ key: Inventory, generation: 0 })) enter(A, Physical)
    else enter(B, SplitTemporary)

  action retryRecreatedStage(strategy: Strategy): bool = {
    val openedOld = Opened({ key: Primary, generation: 0 })
    if (s.generations.get(Primary) == 0) {
      if (s.claims.get(A) == Idle) open(A, Primary)
      else if (s.claims.get(A) == openedOld) enter(A, Physical)
      else if (s.claims.get(B) == Idle) open(B, Primary)
      else finish(A, true)
    } else if (s.claims.get(B) == openedOld) {
      if (strategy == UncheckedGeneration) enter(B, strategy) else retry(B)
    } else if (s.claims.get(B) == Idle) open(B, Primary)
    else if (s.claims.get(B) == Opened({ key: Primary, generation: 1 })) enter(B, Physical)
    else s' = s
  }

  action retryRecreatedStageStep = retryRecreatedStage(Physical)
  action skipIdentityCheckStep = retryRecreatedStage(UncheckedGeneration)

  val Safety = all {
    writers.forall(writer => match s.claims.get(writer) {
      | Entered(target) => current(target)
      | _ => true
    }),
    leaseKeys.forall(key => {
      val entered = Entered({ key: key, generation: s.generations.get(key) })
      not(s.claims.get(A) == entered and s.claims.get(B) == entered)
    }),
  }
}
