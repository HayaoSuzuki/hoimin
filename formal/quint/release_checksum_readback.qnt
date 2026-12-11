module ReleaseChecksumReadback {
  type File = Missing | Directory | Fifo | Regular(List[int]) | LinkedRegular(List[int])
  type Phase = Prepare | Preflight | Opening | Reading | Equal | Mismatch | OpenFailed | Waiting
  type State = { phase: Phase, expected: List[int], path: File, opened: File, requested: int }

  var s: State

  pure val manifest = [4, 3]
  pure val extended = [4, 3, 2, 1]
  pure val files = Set(Missing, Directory, Fifo, Regular([]), Regular([4]), Regular(manifest),
    Regular([3, 4]), Regular(extended), LinkedRegular(manifest), LinkedRegular(extended))

  pure def regular(file: File): bool = match file {
    | Regular(_) => true
    | LinkedRegular(_) => true
    | _ => false
  }

  pure def contents(file: File): List[int] = match file {
    | Regular(data) => data
    | LinkedRegular(data) => data
    | _ => []
  }

  action init = s' = { phase: Prepare, expected: [], path: Missing, opened: Missing, requested: 0 }

  action start(expected: List[int], path: File, published: bool): bool = all {
    s.phase == Prepare,
    s' = { ...s, phase: if (published) Preflight else Opening, expected: expected, path: path },
  }

  action preflight = all {
    s.phase == Preflight,
    s' = { ...s, phase: if (regular(s.path)) Opening else Mismatch },
  }

  action replacePath(path: File): bool = all {
    s.phase.in(Set(Opening, Reading)),
    s' = { ...s, path: path },
  }

  action openFile(nonblocking: bool): bool = all {
    s.phase == Opening,
    val phase = match s.path {
      | Missing => OpenFailed
      | Directory => Mismatch
      | Fifo => if (nonblocking) Mismatch else Waiting
      | _ => Reading
    }
    s' = { ...s, phase: phase, opened: s.path },
  }

  action readFile(count: int, source: File): bool = all {
    s.phase == Reading,
    val bytes = contents(source)
    val end = if (count < bytes.length()) count else bytes.length()
    s' = { ...s, requested: count,
      phase: if (regular(source) and bytes.slice(0, end) == s.expected) Equal else Mismatch },
  }

  action stopped = all { s.phase.in(Set(Equal, Mismatch, OpenFailed, Waiting)), s' = s }

  action step = any {
    {
      nondet expected = Set([], manifest).oneOf()
      nondet file = files.oneOf()
      nondet published = Set(true, false).oneOf()
      start(expected, file, published)
    },
    preflight,
    { nondet file = files.oneOf() replacePath(file) },
    openFile(true), readFile(s.expected.length() + 1, s.opened), stopped,
  }

  action fifoReplacementWithPolicy(nonblocking: bool): bool = match s.phase {
    | Prepare => start(manifest, Regular(manifest), true)
    | Preflight => preflight
    | Opening => if (s.path == Fifo) openFile(nonblocking) else replacePath(Fifo)
    | _ => stopped
  }

  action fifoReplacementStep = fifoReplacementWithPolicy(true)
  action blockingOpenStep = fifoReplacementWithPolicy(false)

  action oversizedWithCount(count: int): bool = match s.phase {
    | Prepare => start(manifest, Regular(extended), true)
    | Preflight => preflight
    | Opening => openFile(true)
    | Reading => readFile(count, s.opened)
    | _ => stopped
  }

  action oversizedStep = oversizedWithCount(manifest.length() + 1)
  action trustsExactPrefixStep = oversizedWithCount(manifest.length())
  action unboundedReadStep = oversizedWithCount(extended.length())

  action replacementAfterOpenWithPolicy(sameHandle: bool): bool = match s.phase {
    | Prepare => start(manifest, LinkedRegular(manifest), false)
    | Opening => openFile(true)
    | Reading => if (s.path != Regular(extended)) replacePath(Regular(extended))
      else readFile(s.expected.length() + 1, if (sameHandle) s.opened else s.path)
    | _ => stopped
  }

  action replacementAfterOpenStep = replacementAfterOpenWithPolicy(true)
  action readsReplacementStep = replacementAfterOpenWithPolicy(false)

  val Safety = all {
    s.phase != Waiting,
    s.requested <= s.expected.length() + 1,
    if (regular(s.opened) and s.phase.in(Set(Equal, Mismatch))) all {
      s.requested > 0,
      s.phase == (if (contents(s.opened) == s.expected) Equal else Mismatch),
    } else all {
      s.requested == 0,
      s.phase != Equal,
    },
  }
}
