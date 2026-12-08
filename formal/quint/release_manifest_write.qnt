// The inputs stay stable during assembly. A failed write can leave a prefix
// of the prepared manifest, and verification reads without changing it.
module ReleaseManifestWrite {
  type File = Missing | Directory | Previous | Altered | Prefix(int)
  type Transfer = Complete | Refused | Interrupted(int) | CloseFails
  type Mode = Replace(Transfer) | Verify(bool)
  type Access = Untouched | ReadAccess | WriteAccess
  type Result = Pending | ValidationFailed | Written | Verified | Mismatch | ReadFailed | OpenFailed | TransferFailed | CloseFailed
  type Phase = Idle | Preparing | Opening | Writing | Closing | Reading | Done
  type Scenario = Create | ReplacePrevious | RefusePrevious | RefuseMissing | IsDirectory | ZeroBytes | SomeBytes |
    AllBytesWithTransferError | AllBytesWithCloseError | VerifyComplete | VerifyAltered | VerifyTruncated | VerifyMissing |
    VerifyDirectory | RefuseRead | InvalidBeforeWrite | InvalidBeforeRead
  type Config = { file: File, mode: Mode, valid: bool }
  type State = { scenario: Scenario, phase: Phase, file: File, before: File, mode: Mode,
    access: Access, result: Result, retried: bool }

  var s: State
  pure val manifestSize = 1316
  pure val full = Prefix(manifestSize)
  pure val normal: Config = { file: Previous, mode: Replace(Complete), valid: true }
  pure def config(scenario: Scenario): Config = match scenario {
    | Create => { ...normal, file: Missing }
    | ReplacePrevious => normal
    | RefusePrevious => { ...normal, mode: Replace(Refused) }
    | RefuseMissing => { ...normal, file: Missing, mode: Replace(Refused) }
    | IsDirectory => { ...normal, file: Directory }
    | ZeroBytes => { ...normal, mode: Replace(Interrupted(0)) }
    | SomeBytes => { ...normal, mode: Replace(Interrupted(128)) }
    | AllBytesWithTransferError => { ...normal, mode: Replace(Interrupted(10000)) }
    | AllBytesWithCloseError => { ...normal, mode: Replace(CloseFails) }
    | VerifyComplete => { ...normal, file: full, mode: Verify(true) }
    | VerifyAltered => { ...normal, file: Altered, mode: Verify(true) }
    | VerifyTruncated => { ...normal, file: Prefix(manifestSize - 1), mode: Verify(true) }
    | VerifyMissing => { ...normal, file: Missing, mode: Verify(false) }
    | VerifyDirectory => { ...normal, file: Directory, mode: Verify(false) }
    | RefuseRead => { ...normal, file: full, mode: Verify(false) }
    | InvalidBeforeWrite => { ...normal, mode: Replace(Interrupted(0)), valid: false }
    | InvalidBeforeRead => { ...normal, mode: Verify(false), valid: false }
  }

  pure def writing(mode: Mode): bool = match mode {
    | Replace(_) => true
    | Verify(_) => false
  }

  pure def event(mode: Mode): Transfer = match mode {
    | Replace(transfer) => transfer
    | Verify(_) => Complete
  }

  pure def transferred(count: int): File = Prefix(if (count < manifestSize) count else manifestSize)

  action init = s' = { scenario: ReplacePrevious, phase: Idle, file: Previous, before: Previous,
    mode: Replace(Complete), access: Untouched, result: Pending, retried: false }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle,
    val initial = config(scenario)
    s' = { ...s, scenario: scenario, phase: Preparing, file: initial.file, before: initial.file, mode: initial.mode },
  }

  action prepare = all {
    s.phase == Preparing,
    s' = if (not(config(s.scenario).valid)) { ...s, phase: Done, result: ValidationFailed }
      else if (writing(s.mode)) { ...s, phase: Opening }
      else if (s.file.in(Set(Missing, Directory))) { ...s, phase: Done, result: Mismatch }
      else { ...s, phase: Reading },
  }

  action openWrite(truncateBeforeOpen: bool): bool = all {
    s.phase == Opening,
    s' = if (s.file == Directory or event(s.mode) == Refused)
      { ...s, phase: Done, access: WriteAccess, result: OpenFailed,
        file: if (truncateBeforeOpen) Prefix(0) else s.file }
    else { ...s, phase: Writing, access: WriteAccess, file: Prefix(0) },
  }

  action transfer = all {
    s.phase == Writing,
    s' = match event(s.mode) {
      | Interrupted(count) => { ...s, phase: Done, file: transferred(count), result: TransferFailed }
      | _ => { ...s, phase: Closing, file: full }
    },
  }

  action close = all {
    s.phase == Closing,
    s' = { ...s, phase: Done, result: if (event(s.mode) == CloseFails) CloseFailed else Written },
  }

  action read = all {
    s.phase == Reading,
    val readable = s.mode != Verify(false)
    s' = { ...s, phase: Done, access: ReadAccess,
      result: if (not(readable)) ReadFailed else if (s.file == full) Verified else Mismatch },
  }

  action again(mode: Mode): bool = all {
    s.phase == Done,
    not(s.retried),
    s' = { ...s, phase: Preparing, mode: mode, before: s.file,
      access: Untouched, result: Pending, retried: true },
  }

  action advance(truncateBeforeOpen: bool): bool = match s.phase {
    | Preparing => prepare
    | Opening => openWrite(truncateBeforeOpen)
    | Writing => transfer
    | Closing => close
    | Reading => read
    | _ => s' = s
  }

  pure val cases = Set(Create, ReplacePrevious, RefusePrevious, RefuseMissing, IsDirectory, ZeroBytes, SomeBytes,
    AllBytesWithTransferError, AllBytesWithCloseError, VerifyComplete, VerifyAltered, VerifyTruncated, VerifyMissing,
    VerifyDirectory, RefuseRead, InvalidBeforeWrite, InvalidBeforeRead)

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else advance(false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false)
  action repeatStep(scenario: Scenario, mode: Mode): bool = if (s.phase == Idle) begin(scenario)
    else if (s.phase == Done and not(s.retried)) again(mode) else advance(false)

  action refusedOpenStep = scenarioStep(RefusePrevious)
  action verifyPartialStep = repeatStep(SomeBytes, Verify(true))
  action verifyAfterCloseErrorStep = repeatStep(AllBytesWithCloseError, Verify(true))
  action retryTransferStep = repeatStep(SomeBytes, Replace(Complete))
  action truncateRefusedOpenStep = if (s.phase == Idle) begin(RefusePrevious) else advance(true)

  val Safety = all {
    (s.phase == Done) iff s.result != Pending,
    (not(writing(s.mode)) or s.result.in(Set(ValidationFailed, OpenFailed))) implies s.file == s.before,
    (s.result == ValidationFailed) implies s.access == Untouched,
    (s.result == OpenFailed) implies s.access == WriteAccess,
    (s.phase == Writing) implies s.file == Prefix(0) and s.access == WriteAccess,
    (s.phase == Closing or s.result.in(Set(Written, CloseFailed))) implies s.file == full and s.access == WriteAccess,
    (s.result == TransferFailed) implies match event(s.mode) {
      | Interrupted(count) => s.file == transferred(count) and s.access == WriteAccess
      | _ => false
    },
    (s.result == Verified) implies s.file == full and s.access == ReadAccess,
    (s.result == ReadFailed) implies s.access == ReadAccess,
  }
}
