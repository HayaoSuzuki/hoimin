module OutputRingFinalization {
  type Phase = Initial | Ready | PrefixReversed | SuffixReversed | Rotated | Finished
  type Input = { stream: List[int], capacity: int, marker: List[int] }
  type State = { phase: Phase, input: Input, file: List[int], position: int, scratch: int }

  var s: State

  action init = s' = { phase: Initial, input: { stream: List(), capacity: 0, marker: List() },
    file: List(), position: 0, scratch: 0 }

  pure def reversed(bytes: List[int]): List[int] =
    bytes.foldl(List(), (prefix, byte) => List(byte).concat(prefix))

  pure def newest(input: Input): List[int] =
    input.stream.slice(input.stream.length() - input.capacity, input.stream.length())

  pure def expected(input: Input): List[int] =
    if (input.marker.length() < input.capacity)
      input.marker.concat(newest(input).slice(input.marker.length(), input.capacity))
    else newest(input)

  action scenario(input: Input, allocateScratch: bool): bool = match s.phase {
    | Initial => {
      val pos = if (input.capacity == 0) 0 else input.stream.length() % input.capacity
      val split = input.capacity - pos
      val bytes = newest(input)
      s' = { phase: Ready, input: input, position: pos, scratch: 0,
        file: bytes.slice(split, input.capacity).concat(bytes.slice(0, split)) }
    }
    | Ready => s' = { ...s, phase: if (s.position == 0) Rotated else PrefixReversed,
      scratch: if (allocateScratch) s.input.capacity else 0,
      file: reversed(s.file.slice(0, s.position)).concat(s.file.slice(s.position, s.input.capacity)) }
    | PrefixReversed => s' = { ...s, phase: SuffixReversed,
      file: s.file.slice(0, s.position).concat(reversed(s.file.slice(s.position, s.input.capacity))) }
    | SuffixReversed => s' = { ...s, phase: Rotated, file: reversed(s.file) }
    | Rotated => s' = { ...s, phase: Finished,
      file: if (s.input.marker.length() < s.input.capacity)
        s.input.marker.concat(s.file.slice(s.input.marker.length(), s.input.capacity)) else s.file }
    | Finished => all { s.phase != Finished, s' = s }
  }

  pure val wrapped = { stream: List(1, 2, 3, 4, 5, 6, 7), capacity: 5, marker: List(9, 8) }
  action wrappedStep = scenario(wrapped, false)
  action alignedStep = scenario({ ...wrapped, stream: List(1, 2, 3, 4, 5, 6), capacity: 3 }, false)
  action markerBoundaryStep = scenario({ ...wrapped, capacity: 2 }, false)
  action emptyStep = scenario({ ...wrapped, capacity: 0 }, false)
  action stagingCopyStep = scenario(wrapped, true)

  action step = any { wrappedStep, alignedStep, markerBoundaryStep, emptyStep }

  val Safety = all {
    s.file.length() == s.input.capacity,
    s.file.length() + s.scratch <= s.input.capacity,
    (s.phase == Rotated) implies (s.file == newest(s.input)),
    (s.phase == Finished) implies (s.file == expected(s.input)),
  }
}
