module WindowsRootExitRegistry {
  type Root = { id: int, pid: int, signaled: bool, notified: bool }
  type Packet = { target: int, checkOk: bool }
  type Command = Initial | Register(int) | Signal(int) | Exit(Packet) | Recheck(Packet) | Zero(bool)
  type State = { roots: List[Root], next: int, steps: int, last: Command,
    failed: bool, removedUnsignaled: bool }
  var s: State

  action init = s' = { roots: [], next: 1, steps: 0, last: Initial,
    failed: false, removedUnsignaled: false }

  pure def replaceRoot(roots: List[Root], replacement: Root): List[Root] =
    roots.foldl([], (updated, root) =>
      updated.append(if (root.id == replacement.id) replacement else root))

  pure def checkRoot(before: State, root: Root, checkOk: bool, legacy: bool): State = {
    val notified = { ...root, notified: true }
    if (legacy or (checkOk and root.signaled)) {
      ...before,
      roots: before.roots.select(other => other.id != root.id),
      removedUnsignaled: not(root.signaled),
    }
    else { ...before,
      roots: replaceRoot(before.roots, notified),
      failed: not(checkOk),
    }
  }

  pure def checkFirst(before: State, matching: List[Root], ok: bool, legacy: bool): State =
    if (matching.length() == 0) before else checkRoot(before, matching.nth(0), ok, legacy)

  pure def execute(before: State, command: Command, legacy: bool): State =
    match command {
      | Initial => before
      | Register(pid) => { ...before, next: before.next + 1,
          roots: before.roots.append({ id: before.next, pid: pid, signaled: false, notified: false }) }
      | Signal(id) => { ...before, roots: before.roots.foldl([], (updated, root) =>
          updated.append(if (root.id == id) { ...root, signaled: true } else root)) }
      | Exit(packet) => checkFirst(before, before.roots.select(root => root.pid == packet.target),
          packet.checkOk, legacy)
      | Recheck(probe) => checkFirst(before,
          before.roots.select(root => root.id == probe.target and root.notified), probe.checkOk, false)
      | Zero(confirmed) => if (confirmed) { ...before, roots: [] } else before
    }

  action apply(command: Command, legacy: bool): bool =
    s' = execute({ ...s, steps: s.steps + 1, last: command, failed: false,
      removedUnsignaled: false }, command, legacy)

  action scenario(commands: List[Command], legacy: bool): bool =
    if (s.steps == commands.length()) s' = s
    else apply(commands.nth(s.steps), legacy)

  pure def exit(pid: int, ok: bool): Command = Exit({ target: pid, checkOk: ok })
  pure def recheck(id: int, ok: bool): Command = Recheck({ target: id, checkOk: ok })

  action earlyExitStep = scenario([Register(1), exit(1, true), recheck(1, true),
    Signal(1), recheck(1, true)], false)
  action recycledPidStep = scenario([Register(1), Signal(1), Zero(true), Register(1),
    exit(1, true), recheck(2, true), Signal(2), recheck(2, true)], false)
  action probeFailureStep = scenario([Register(1), Signal(1), exit(1, false), recheck(1, false),
    recheck(1, true)], false)
  action oldestFirstStep = scenario([Register(1), Register(2), Register(1), Signal(1), Signal(3),
    exit(1, true), exit(1, true), recheck(2, true)], false)
  action emptyProofStep = scenario([Register(1), Register(2), exit(3, false), Zero(false),
    exit(2, true), Zero(true)], false)
  action legacyStep = scenario([Register(1), Signal(1), Zero(true), Register(1), exit(1, true)], true)

  action step = {
    nondet pid = Set(1, 2, 3).oneOf()
    nondet id = 1.to(s.next).oneOf()
    nondet ok = Bool.oneOf()
    nondet command = Set(Register(pid), Signal(id), exit(pid, ok), recheck(id, ok), Zero(ok)).oneOf()
    apply(command, false)
  }

  val Safety = not(s.removedUnsignaled)
}
