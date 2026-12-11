module SmokeArchiveExtract {
  type Phase = Prepare | Copying | Staged | Published | Refused
  type Destination = Free | Occupied | RenameError
  type Visible = Absent | Existing | Executable(List[int])
  type Extraction = { phase: Phase, source: List[int], destination: Destination,
    staged: List[int], largestRead: int, eof: bool, visible: Visible }

  var s: Extraction

  pure val chunkLimit = 2

  action init = s' = { phase: Prepare, source: [], destination: Free,
    staged: [], largestRead: 0, eof: false, visible: Absent }

  action openMember(source: List[int], destination: Destination, valid: bool): bool = all {
    s.phase == Prepare,
    s' = { ...s, source: source, destination: destination,
      phase: if (valid) Copying else Refused,
      visible: if (destination == Occupied) Existing else Absent },
  }

  action readChunk(bounded: bool, writeOk: bool): bool = {
    val offset = s.staged.length()
    val remaining = s.source.length() - offset
    val count = if (bounded and remaining > chunkLimit) chunkLimit else remaining
    val largest = if (s.largestRead > count) s.largestRead else count
    all {
      s.phase == Copying,
      remaining > 0,
      s' = if (writeOk) { ...s, largestRead: largest,
        staged: s.staged.concat(s.source.slice(offset, offset + count)) }
        else { ...s, phase: Refused, largestRead: largest, staged: [] },
    }
  }

  action failRead = all {
    s.phase == Copying,
    s' = { ...s, phase: Refused, staged: [] },
  }

  action finishRead = all {
    s.phase == Copying,
    s.source.length() == s.staged.length(),
    s' = { ...s, eof: true,
      phase: if (s.staged.length() == 0) Refused else Staged },
  }

  action publish(waitForEof: bool): bool = all {
    s.phase == Staged or (not(waitForEof) and s.phase == Copying and s.staged.length() > 0),
    s' = if (s.destination == Free) { ...s, phase: Published,
        visible: Executable(s.staged), staged: [] }
      else { ...s, phase: Refused, staged: [] },
  }

  action stopped = all { s.phase.in(Set(Published, Refused)), s' = s }

  action step = any {
    {
      nondet source = Set([], [4], [4, 3], [4, 3, 2], [4, 3, 2, 1, 0]).oneOf()
      nondet destination = Set(Free, Occupied, RenameError).oneOf()
      nondet valid = Set(true, false).oneOf()
      openMember(source, destination, valid)
    },
    readChunk(true, true), readChunk(true, false), failRead, finishRead, publish(true), stopped,
  }

  action successfulWithPolicy(bounded: bool, waitForEof: bool): bool = match s.phase {
    | Prepare => openMember([4, 3, 2, 1, 0], Free, true)
    | Copying =>
        if (not(waitForEof) and s.staged.length() > 0) publish(false)
        else if (s.staged.length() == s.source.length()) finishRead
        else readChunk(bounded, true)
    | Staged => publish(true)
    | _ => stopped
  }

  action successfulStep = successfulWithPolicy(true, true)
  action readsAllAtOnceStep = successfulWithPolicy(false, true)
  action publishesBeforeEofStep = successfulWithPolicy(true, false)

  action corruptMemberStep = match s.phase {
    | Prepare => openMember([4, 3, 2], Free, true)
    | Copying => if (s.staged.length() == 0) readChunk(true, true) else failRead
    | _ => stopped
  }

  val Safety = all {
    s.largestRead <= chunkLimit,
    s.staged == s.source.slice(0, s.staged.length()),
    (s.phase.in(Set(Published, Refused))) implies s.staged.length() == 0,
    (s.destination == Occupied) == (s.visible == Existing),
    match s.visible {
      | Executable(data) => s.phase == Published and s.destination == Free and s.eof
          and data == s.source and data.length() > 0
      | _ => s.phase != Published
    },
  }
}
