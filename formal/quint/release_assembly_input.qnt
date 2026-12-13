module ReleaseAssemblyInput {
  type Entry = Missing | Regular(int) | Directory | Fifo
  type Phase = Inspecting | Opening | Copying | Finished | Waiting
  type State = { phase: Phase, path: Entry, inspected: Entry, opened: Entry, copied: Entry }

  var s: State

  pure def regular(entry: Entry): bool = match entry {
    | Regular(_) => true
    | _ => false
  }

  action init = s' = {
    phase: Inspecting, path: Regular(0), inspected: Missing, opened: Missing, copied: Missing,
  }

  action replace(nextEntry: Entry): bool = all {
    s.phase.in(Set(Inspecting, Opening, Copying)),
    s' = { ...s, path: nextEntry },
  }

  action inspect = all {
    s.phase == Inspecting,
    s' = if (regular(s.path)) { ...s, phase: Opening, inspected: s.path }
      else { ...s, phase: Finished },
  }

  action openInput(bindIdentity: bool, nonblocking: bool): bool = all {
    s.phase == Opening,
    s' = if (s.path == Fifo and not(nonblocking)) { ...s, phase: Waiting }
      else if (regular(s.path) and (not(bindIdentity) or s.inspected == s.path))
        { ...s, phase: Copying, opened: s.path }
      else { ...s, phase: Finished },
  }

  action copyInput = all {
    s.phase == Copying,
    s' = { ...s, phase: Finished, copied: s.opened },
  }

  action stopped = all { s.phase.in(Set(Finished, Waiting)), s' = s }

  action step = any {
    { nondet entry = Set(Missing, Regular(0), Regular(1), Directory, Fifo).oneOf()
      replace(entry)
    },
    inspect, openInput(true, true), copyInput, stopped,
  }

  action replacementWith(bindIdentity: bool): bool = match s.phase {
    | Inspecting => inspect
    | Opening => if (s.path == Regular(1)) openInput(bindIdentity, true) else replace(Regular(1))
    | Copying => copyInput
    | _ => stopped
  }

  action refusesReplacementStep = replacementWith(true)
  action acceptsReplacementStep = replacementWith(false)

  val Safety = all {
    s.phase != Waiting,
    s.phase == Copying implies (regular(s.inspected) and s.opened == s.inspected),
    s.copied != Missing implies (regular(s.inspected) and s.copied == s.inspected),
  }
}
