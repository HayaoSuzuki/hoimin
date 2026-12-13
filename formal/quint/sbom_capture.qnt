// Command outcomes and Cargo.lock changes affect only the private workspace.
module SbomCapture {
  type Phase = Starting | RunningCommands | CheckingResult | WritingOutput | ReadyToReplace | Done
  type Lock = Original | Changed | Missing
  type Body = Complete | WrongVersion | CargoError | MissingBom | InvalidBom | RustcError
  type Destination = Separate | LockPath | FirstSidecar
  type Transfer = ParentError | FailedBeforeBytes | WrotePrefix | WroteAllBeforeError | Written
  type Replacement = Replaced | RenameError | ReplacedBeforeError
  type Output = Previous | Prefix | Capture
  type Outcome = Pending | AliasRejected | PrecleanFailed | InspectFailed |
    BodyFailed | LockChanged | MkdirFailed | WriteFailed | Interrupted | Succeeded
  type State = { phase: Phase, destination: Destination, body: Body, privateLock: Lock,
    sidecars: Set[int], output: Output, result: Outcome }

  var s: State
  pure val members = Set(0, 1, 2, 3)
  pure val initial: State = { phase: Starting, destination: Separate, body: Complete,
    privateLock: Original, sidecars: members, output: Previous, result: Pending }
  action init = s' = initial

  action preclean(destination: Destination, blocked: bool, allowAlias: bool): bool = all {
    s.phase == Starting,
    s' = if (destination != Separate and not(allowAlias)) {
        ...s, destination: destination, phase: Done, result: AliasRejected,
      } else {
        ...s, destination: destination, sidecars: if (blocked) members.exclude(Set(0)) else Set(),
        phase: if (blocked) Done else RunningCommands,
        result: if (blocked) PrecleanFailed else Pending,
      },
  }

  action runCommands(body: Body, privateLock: Lock): bool = all {
    s.phase == RunningCommands,
    s' = { ...s, phase: CheckingResult, body: body, privateLock: privateLock },
  }

  action checkResult(inspected: bool, allowChanged: bool): bool = all {
    s.phase == CheckingResult,
    s' = if (s.body != Complete) { ...s, phase: Done, result: BodyFailed }
      else if (not(inspected)) { ...s, phase: Done, result: InspectFailed }
      else if (s.privateLock != Original and not(allowChanged)) { ...s, phase: Done, result: LockChanged }
      else { ...s, phase: WritingOutput },
  }

  action stageOutput(transfer: Transfer, exposePrefix: bool): bool = all {
    s.phase == WritingOutput,
    s' = if (transfer == Written) { ...s, phase: ReadyToReplace } else {
        ...s, phase: Done, result: if (transfer == ParentError) MkdirFailed else WriteFailed,
        output: if (transfer == WrotePrefix and exposePrefix) Prefix else Previous,
      },
  }

  action installOutput(replacement: Replacement): bool = all {
    s.phase == ReadyToReplace,
    s' = { ...s, phase: Done, result: if (replacement == Replaced) Succeeded else WriteFailed,
      output: if (replacement == RenameError) Previous else Capture },
  }

  action stopBeforeReplace: bool = all {
    s.phase.in(Set(WritingOutput, ReadyToReplace)),
    s' = { ...s, phase: Done, result: Interrupted },
  }

  action step = match s.phase {
    | Starting => {
        nondet destination = Set(Separate, LockPath, FirstSidecar).oneOf()
        nondet blocked = Bool.oneOf()
        preclean(destination, blocked, false)
      }
    | RunningCommands => {
        nondet body = Set(Complete, WrongVersion, CargoError, MissingBom, InvalidBom, RustcError).oneOf()
        nondet lock = Set(Original, Changed, Missing).oneOf()
        runCommands(body, lock)
      }
    | CheckingResult => {
        nondet inspected = Bool.oneOf()
        checkResult(inspected, false)
      }
    | WritingOutput => {
        nondet transfer = Set(ParentError, FailedBeforeBytes, WrotePrefix, WroteAllBeforeError, Written).oneOf()
        any { stageOutput(transfer, false), stopBeforeReplace }
      }
    | ReadyToReplace => {
        nondet replacement = Set(Replaced, RenameError, ReplacedBeforeError).oneOf()
        any { installOutput(replacement), stopBeforeReplace }
      }
    | Done => s' = s
  }

  action scenario(destination: Destination, lock: Lock, body: Body, inspected: bool,
      transfer: Transfer, allowChanged: bool): bool = match s.phase {
    | Starting => preclean(destination, false, false)
    | RunningCommands => runCommands(body, lock)
    | CheckingResult => checkResult(inspected, allowChanged)
    | WritingOutput => stageOutput(transfer, false)
    | ReadyToReplace => installOutput(Replaced)
    | Done => s' = s
  }

  action changedLockStep = scenario(Separate, Changed, Complete, true, Written, false)
  action deletedLockWithCargoErrorStep = scenario(Separate, Missing, CargoError, true, Written, false)
  action inspectPrivateLockStep = scenario(Separate, Changed, Complete, false, Written, false)
  action lockAliasStep = scenario(LockPath, Original, Complete, true, Written, false)
  action sidecarAliasStep = scenario(FirstSidecar, Original, Complete, true, Written, false)
  action partialWriteStep = scenario(Separate, Original, Complete, true, WrotePrefix, false)
  action acceptsChangedLockStep = scenario(Separate, Changed, Complete, true, Written, true)

  action exposeDraftPrefixStep = if (s.phase == WritingOutput)
    stageOutput(WrotePrefix, true) else partialWriteStep

  action allowManagedOutputStep = if (s.phase == Starting)
    preclean(LockPath, false, true) else s' = s

  val Safety = all {
    s.output != Prefix,
    s.phase == Done iff s.result != Pending,
    (s.phase != Starting and s.destination != Separate) implies
      (s.result == AliasRejected and s.sidecars == members and s.output == Previous),
    (s.result == Interrupted or s.phase == ReadyToReplace) implies s.output == Previous,
    (s.phase.in(Set(WritingOutput, ReadyToReplace)) or s.output != Previous) implies
      (s.body == Complete and s.privateLock == Original and s.sidecars == Set()),
    s.result.in(Set(LockChanged, BodyFailed, InspectFailed)) implies
      (s.sidecars == Set() and s.output == Previous),
    (s.result == PrecleanFailed) implies (s.sidecars == members.exclude(Set(0)) and s.output == Previous),
    (s.result == Succeeded) implies s.output == Capture,
  }
}
