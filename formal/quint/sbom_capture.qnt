// A capture starts with a readable lock file and four possible stale sidecars.
// Index 1 is the representative unlink failure. The first sidecar is at index 0.
module SbomCapture {
  type Phase = Starting | RunningCommands | InspectingLock | RestoringLock |
    CleaningSidecars | CheckingResult | WritingOutput | ReadyToReplace | Done
  type Lock = Original | Changed | Missing | LockPrefix | LockCapture
  type Body = Complete | WrongVersion | CargoError | MissingBom | InvalidBom | RustcError
  type Destination = Separate | LockPath | FirstSidecar
  type Transfer = ParentError | FailedBeforeBytes | WrotePrefix | WroteAllBeforeError | Written
  type Replacement = Replaced | RenameError | ReplacedBeforeError
  type Output = Previous | Prefix | Capture
  type Outcome = Pending | AliasRejected | PrecleanFailed | InspectFailed | RestoreFailed | CleanupFailed |
    BodyFailed | LockChanged | MkdirFailed | WriteFailed | Interrupted | Succeeded
  type State = { phase: Phase, destination: Destination, body: Body, lock: Lock,
    changed: bool, sidecars: Set[int], output: Output, result: Outcome }

  var s: State
  pure val members = Set(0, 1, 2, 3)
  pure val initial: State = { phase: Starting, destination: Separate, body: Complete,
    lock: Original, changed: false, sidecars: members, output: Previous, result: Pending }
  action init = s' = initial

  pure def afterUnlink(files: Set[int], blocked: bool): Set[int] =
    if (blocked) files.filter(i => i >= 1) else Set()

  pure def possibleSidecars(body: Body): Set[Set[int]] = match body {
    | WrongVersion => Set(Set())
    | MissingBom => Set(Set(), Set(1, 2, 3))
    | CargoError => Set(Set(), Set(0), members)
    | _ => Set(Set(0), members)
  }

  action preclean(destination: Destination, blocked: bool, allowAlias: bool): bool = all {
    s.phase == Starting,
    s' = if (destination != Separate and not(allowAlias)) {
        ...s, destination: destination, phase: Done, result: AliasRejected,
      } else {
        ...s, destination: destination, sidecars: afterUnlink(s.sidecars, blocked),
        phase: if (blocked) Done else RunningCommands,
        result: if (blocked) PrecleanFailed else Pending,
      },
  }

  action runCommands(body: Body, lock: Lock, generated: Set[int]): bool = all {
    s.phase == RunningCommands,
    possibleSidecars(body).contains(generated),
    s' = { ...s, phase: InspectingLock, body: body, lock: lock, sidecars: generated },
  }

  action inspectLock(ok: bool): bool = all {
    s.phase == InspectingLock,
    s' = if (not(ok)) { ...s, phase: Done, result: InspectFailed }
      else if (s.lock == Original) { ...s, phase: CleaningSidecars }
      else { ...s, phase: RestoringLock, changed: true },
  }

  action restoreLock(ok: bool): bool = all {
    s.phase == RestoringLock,
    s' = if (ok) { ...s, phase: CleaningSidecars, lock: Original }
      else { ...s, phase: Done, result: RestoreFailed },
  }

  action cleanSidecars(blocked: bool): bool = all {
    s.phase == CleaningSidecars,
    blocked implies s.sidecars.contains(1),
    s' = { ...s, sidecars: afterUnlink(s.sidecars, blocked),
      phase: if (blocked) Done else CheckingResult,
      result: if (blocked) CleanupFailed else Pending },
  }

  action checkResult(allowChanged: bool): bool = all {
    s.phase == CheckingResult,
    s' = if (s.body != Complete) { ...s, phase: Done, result: BodyFailed }
      else if (s.changed and not(allowChanged)) { ...s, phase: Done, result: LockChanged }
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

  action chooseDestination = {
    nondet destination = Set(Separate, LockPath, FirstSidecar).oneOf()
    nondet blocked = Set(false, true).oneOf()
    preclean(destination, blocked, false)
  }

  action chooseBody = {
    nondet body = Set(Complete, WrongVersion, CargoError, MissingBom, InvalidBom, RustcError).oneOf()
    nondet lock = Set(Original, Changed, Missing).oneOf()
    nondet generated = possibleSidecars(body).oneOf()
    runCommands(body, lock, generated)
  }

  action chooseWrite = {
    nondet transfer = Set(ParentError, FailedBeforeBytes, WrotePrefix, WroteAllBeforeError, Written).oneOf()
    stageOutput(transfer, false)
  }

  action step = {
    nondet ok = Set(false, true).oneOf()
    nondet replacement = Set(Replaced, RenameError, ReplacedBeforeError).oneOf()
    match s.phase {
      | Starting => chooseDestination
      | RunningCommands => chooseBody
      | InspectingLock => inspectLock(ok)
      | RestoringLock => restoreLock(ok)
      | CleaningSidecars => cleanSidecars(not(ok))
      | CheckingResult => checkResult(false)
      | WritingOutput => any { chooseWrite, stopBeforeReplace }
      | ReadyToReplace => any { installOutput(replacement), stopBeforeReplace }
      | Done => s' = s
    }
  }

  action scenario(destination: Destination, lock: Lock, body: Body, blocked: bool,
      transfer: Transfer, allowChanged: bool): bool = match s.phase {
    | Starting => preclean(destination, false, false)
    | RunningCommands => runCommands(body, lock, members)
    | InspectingLock => inspectLock(true)
    | RestoringLock => restoreLock(true)
    | CleaningSidecars => cleanSidecars(blocked)
    | CheckingResult => checkResult(allowChanged)
    | WritingOutput => stageOutput(transfer, false)
    | ReadyToReplace => installOutput(Replaced)
    | Done => s' = s
  }

  action changedLockStep = scenario(Separate, Changed, Complete, false, Written, false)
  action deletedLockWithCargoErrorStep = scenario(Separate, Missing, CargoError, false, Written, false)
  action cleanupMasksCargoErrorStep = scenario(Separate, Changed, CargoError, true, Written, false)
  action lockAliasStep = scenario(LockPath, Original, Complete, false, Written, false)
  action sidecarAliasStep = scenario(FirstSidecar, Original, Complete, false, Written, false)
  action partialWriteStep = scenario(Separate, Original, Complete, false, WrotePrefix, false)
  action acceptsChangedLockStep = scenario(Separate, Changed, Complete, false, Written, true)

  action exposeDraftPrefixStep = if (s.phase == WritingOutput)
    stageOutput(WrotePrefix, true) else partialWriteStep

  action allowManagedOutputStep = if (s.phase == Starting)
    preclean(LockPath, false, true) else s' = s

  val Safety = all {
    s.output != Prefix,
    (s.phase != Starting and s.destination != Separate) implies
      (s.result == AliasRejected and s.lock == Original and s.sidecars == members and s.output == Previous),
    (s.result == Interrupted or s.phase == ReadyToReplace) implies s.output == Previous,
    (s.result == RestoreFailed) implies s.lock.in(Set(Changed, Missing)),
    s.sidecars.subseteq(members),
    s.phase == Done iff s.result != Pending,
    (s.phase == CheckingResult) implies (s.lock == Original and s.sidecars == Set()),
    (s.phase.in(Set(WritingOutput, ReadyToReplace)) or s.output != Previous) implies (s.body == Complete and not(s.changed)),
    s.result.in(Set(LockChanged, BodyFailed)) implies
      (s.lock == Original and s.sidecars == Set() and s.output == Previous),
    (s.result == CleanupFailed) implies (s.lock == Original and s.sidecars.contains(1)
      and not(s.sidecars.contains(0)) and s.output == Previous),
    (s.result == Succeeded and s.destination == Separate) implies
      (s.lock == Original and s.sidecars == Set() and s.output == Capture),
  }
}
