module WindowsRootRegistrySweep {
  type Reply = Running | Signaled | Failed
  type Root = { id: int, reply: Reply }
  type Update = { id: int, reply: Reply }
  type Command = Initial | Register | SetReply(Update) | Sweep(int) | RecordExit(int) | RecordEmpty
  type Mode = Current | WaitForPacket | RestartEveryBatch
  type State = { visited: List[Root], pending: List[Root], appended: List[Root],
    next: int, steps: int, last: Command, checked: List[Root], due: List[Root] }
  var s: State

  action init = s' = { visited: [], pending: [], appended: [], next: 1, steps: 0,
    last: Initial, checked: [], due: [] }

  pure def entries(before: State): List[Root] =
    before.visited.concat(before.pending).concat(before.appended)

  pure def startRound(before: State): State =
    { ...before, visited: [], pending: entries(before), appended: [] }

  pure def prefix(roots: List[Root], count: int): List[Root] =
    roots.slice(0, if (count < roots.length()) count else roots.length())

  pure def sweep(before: State, budget: int, mode: Mode): State =
    if (budget == 0) before
    else {
      val scheduled = if (before.pending.length() == 0) startRound(before) else before
      val chosen = if (mode == RestartEveryBatch) startRound(before) else scheduled
      val checked = prefix(chosen.pending, budget)
      { ...chosen,
        checked: checked,
        due: prefix(scheduled.pending, budget),
        visited: chosen.visited.concat(checked.select(root => mode == WaitForPacket or root.reply != Signaled)),
        pending: chosen.pending.slice(checked.length(), chosen.pending.length()),
      }
    }

  pure def update(roots: List[Root], reply: Update): List[Root] =
    roots.foldl([], (out, root) =>
      out.append(if (root.id == reply.id) { ...root, reply: reply.reply } else root))

  pure def retire(roots: List[Root], id: int): List[Root] =
    roots.select(root => root.id != id or root.reply != Signaled)

  pure def execute(before: State, command: Command, mode: Mode): State =
    match command {
      | Initial => before
      | Register => { ...before, next: before.next + 1,
          appended: before.appended.append({ id: before.next, reply: Running }) }
      | SetReply(reply) => { ...before, visited: update(before.visited, reply),
          pending: update(before.pending, reply), appended: update(before.appended, reply) }
      | Sweep(budget) => sweep(before, budget, mode)
      | RecordExit(id) => { ...before, visited: retire(before.visited, id),
          pending: retire(before.pending, id), appended: retire(before.appended, id) }
      | RecordEmpty => { ...before, visited: [], pending: [], appended: [] }
    }

  action apply(command: Command, mode: Mode): bool =
    s' = execute({ ...s, steps: s.steps + 1, last: command, checked: [], due: [] }, command, mode)

  action scenario(commands: List[Command], mode: Mode): bool =
    if (s.steps == commands.length()) s' = s
    else apply(commands.nth(s.steps), mode)

  pure def outcome(id: int, reply: Reply): Command = SetReply({ id: id, reply: reply })

  action missingNoticeStep = scenario([Register, Register, outcome(2, Signaled), Sweep(1), Sweep(1)], Current)
  action failedProbeStep = scenario([Register, Register, outcome(1, Failed), outcome(2, Signaled),
    Sweep(2), outcome(1, Signaled), Sweep(2)], Current)
  action appendDuringRoundStep = scenario([Register, Register, Sweep(1), Register,
    outcome(2, Signaled), outcome(3, Signaled), Sweep(0), Sweep(2), Sweep(2)], Current)
  action removalsStep = scenario([Register, Register, Register, Register, Sweep(1), outcome(1, Signaled),
    RecordExit(1), outcome(3, Signaled), RecordExit(3), Sweep(2), RecordEmpty, Sweep(1)], Current)
  action packetOnlyStep = scenario([Register, Register, outcome(2, Signaled), Sweep(2)], WaitForPacket)
  action restartedStep = scenario([Register, Register, outcome(2, Signaled), Sweep(1), Sweep(1)],
    RestartEveryBatch)

  action step = {
    nondet id = 1.to(s.next).oneOf()
    nondet reply = Set(Running, Signaled, Failed).oneOf()
    nondet budget = Set(0, 1, 2, 3).oneOf()
    nondet command = Set(Register, outcome(id, reply), Sweep(budget), RecordExit(id), RecordEmpty).oneOf()
    apply(command, Current)
  }

  val Safety = all {
    s.checked == s.due,
    s.checked.select(root =>
      (entries(s).select(entry => entry.id == root.id).length() != 0) !=
        (root.reply != Signaled)).length() == 0,
  }
}
