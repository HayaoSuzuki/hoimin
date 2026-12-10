module ReleaseVersionText {
  type Terminator = Lf | Crlf | EndOfFile
  type Version = Original | Stable | Dev
  type Document = { version: Version, endings: List[Terminator] }
  type Phase = AwaitingInput | Idle | Preparing | Staged
  type State = { phase: Phase, attempts: int, requested: Version,
    original: Document, disk: Document, before: Document, draft: Document }

  var s: State

  pure val initialText: Document = { version: Original, endings: [Lf, Lf, Lf] }
  action init = s' = { phase: AwaitingInput, attempts: 0, requested: Original,
    original: initialText, disk: initialText, before: initialText, draft: initialText }

  action input(first: Terminator, second: Terminator, last: Terminator): bool = {
    val document = { ...initialText, endings: [first, second, last] }
    all {
      s.phase == AwaitingInput,
      s' = { ...s, phase: Idle, original: document, disk: document, before: document, draft: document },
    }
  }

  action begin(version: Version): bool = all {
    s.phase == Idle and s.attempts < 2,
    s' = { ...s, phase: Preparing, requested: version, attempts: s.attempts + 1, before: s.disk },
  }

  action stage(normalizes: bool): bool = {
    val endings = if (normalizes) s.before.endings.foldl([], (out, end) =>
        out.append(if (end == Crlf) Lf else end))
      else s.before.endings
    all {
      s.phase == Preparing,
      s' = { ...s, phase: Staged, draft: { version: s.requested, endings: endings } },
    }
  }

  action abort = all {
    s.phase.in(Set(Preparing, Staged)),
    s' = { ...s, phase: Idle },
  }

  action install = all {
    s.phase == Staged,
    s' = { ...s, phase: Idle, disk: s.draft },
  }

  action step = match s.phase {
    | AwaitingInput => {
      nondet first = Set(Lf, Crlf).oneOf()
      nondet second = Set(Lf, Crlf).oneOf()
      nondet last = Set(Lf, Crlf, EndOfFile).oneOf()
      input(first, second, last)
    }
    | Idle => {
      nondet version = Set(Stable, Dev).oneOf()
      begin(version)
    }
    | Preparing => any { stage(false), abort }
    | Staged => any { install, abort }
  }

  action mixedLayout(normalizes: bool): bool = match s.phase {
    | AwaitingInput => input(Crlf, Lf, EndOfFile)
    | Idle => begin(if (s.attempts == 0) Dev else Stable)
    | Preparing => stage(normalizes)
    | Staged => install
  }

  action mixedLayoutStep = mixedLayout(false)
  action normalizesCrlfStep = mixedLayout(true)
  action interruptedStep = if (s.phase == Staged and s.attempts == 1) abort else mixedLayoutStep

  val Safety = all {
    s.disk.endings == s.original.endings,
    s.phase.in(Set(Preparing, Staged)) implies s.disk == s.before,
    (s.phase == Staged) implies (
      s.draft.endings == s.before.endings and s.draft.version == s.requested),
  }
}
