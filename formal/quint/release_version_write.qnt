// Every edit reads its path, even when an earlier edit has cached the file.
// Writes begin only after the complete plan has passed the match checks.
module ReleaseVersionWrite {
  type File = CargoManifest | PythonManifest | CargoLock | PythonLock
  type Edit = Workspace | Project | Cli | BudgetMath | Core | Python | LockProject
  type Request = Stable | Dev | Invalid
  type Version = Old | StableVersion | CargoDev | PythonDev | NoVersion
  type Content = { version: Version, crlf: bool, tail: bool, fragment: bool }
  type Transfer = Saved | Refused | Truncated | WrotePrefix | LostTail | SavedThenFailed
  type Phase = Idle | Checking | Writing | Done
  type Result = Pending | Updated | InvalidVersion | ReadFailed | WrongCount | WriteFailed
  type Scenario = StableFiles | DevCrlf | InvalidRequest | NoFinalMatch | DuplicateCargoMatch |
    FailedCachedRead | ChangedCachedRead | ThirdWriteRefused | ThirdWriteTruncated |
    FourthWritePrefix | FullLastWriteError | LastWriteLostTail
  type Inputs = { request: Request, crlf: bool, wrongEdit: Set[Edit], badRead: Set[Edit],
    changedRead: Set[Edit], failedFile: File, transfer: Transfer }
  type State = { scenario: Scenario, phase: Phase, before: File -> Content, disk: File -> Content,
    cached: Set[File], reads: int, checked: int, attempted: int, result: Result }

  var s: State
  pure val files = [CargoManifest, PythonManifest, CargoLock, PythonLock]
  pure val edits = [Workspace, Project, Cli, BudgetMath, Core, Python, LockProject]
  pure val allFiles = files.indices().map(i => files.nth(i))
  pure val standard: Inputs = { request: Stable, crlf: false, wrongEdit: Set(), badRead: Set(),
    changedRead: Set(), failedFile: CargoLock, transfer: Saved }

  pure def inputs(scenario: Scenario): Inputs = match scenario {
    | StableFiles => standard
    | DevCrlf => { ...standard, request: Dev, crlf: true }
    | InvalidRequest => { ...standard, request: Invalid }
    | NoFinalMatch => { ...standard, wrongEdit: Set(LockProject) }
    | DuplicateCargoMatch => { ...standard, wrongEdit: Set(Core) }
    | FailedCachedRead => { ...standard, badRead: Set(Core) }
    | ChangedCachedRead => { ...standard, changedRead: Set(Core) }
    | ThirdWriteRefused => { ...standard, transfer: Refused }
    | ThirdWriteTruncated => { ...standard, transfer: Truncated }
    | FourthWritePrefix => { ...standard, failedFile: PythonLock, transfer: WrotePrefix }
    | FullLastWriteError => { ...standard, failedFile: PythonLock, transfer: SavedThenFailed }
    | LastWriteLostTail => { ...standard, failedFile: PythonLock, transfer: LostTail }
  }

  pure def fileFor(edit: Edit): File = match edit {
    | Workspace => CargoManifest
    | Project => PythonManifest
    | LockProject => PythonLock
    | _ => CargoLock
  }

  pure def onDisk(request: Request, file: File): Version =
    if (request != Dev) StableVersion
    else if (file.in(Set(PythonManifest, PythonLock))) PythonDev else CargoDev

  pure def initialDisk(crlf: bool): File -> Content =
    allFiles.mapBy(_ => { version: Old, crlf: crlf, tail: true, fragment: false })

  pure def written(transfer: Transfer, original: Content, version: Version): Content = match transfer {
    | Saved => { ...original, version: version, crlf: false }
    | SavedThenFailed => { ...original, version: version, crlf: false }
    | Refused => original
    | Truncated => { version: NoVersion, crlf: false, tail: false, fragment: false }
    | WrotePrefix => { version: NoVersion, crlf: false, tail: false, fragment: true }
    | LostTail => { version: version, crlf: false, tail: false, fragment: false }
  }

  val config = inputs(s.scenario)
  pure val emptyDisk = initialDisk(false)
  action init = s' = { scenario: StableFiles, phase: Idle, before: emptyDisk, disk: emptyDisk,
    cached: Set(), reads: 0, checked: 0, attempted: 0, result: Pending }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle,
    val spec = inputs(scenario)
    val disk = initialDisk(spec.crlf)
    s' = { ...s, scenario: scenario, before: disk, disk: disk,
      phase: if (spec.request == Invalid) Done else Checking,
      result: if (spec.request == Invalid) InvalidVersion else Pending },
  }

  action check(ignoreCachedReadFailure: bool): bool = all {
    s.phase == Checking,
    val edit = edits.nth(s.checked)
    val file = fileFor(edit)
    val cached = s.cached.contains(file)
    val readError = config.badRead.contains(edit) and not(cached and ignoreCachedReadFailure)
    val wrongCount = config.wrongEdit.contains(edit) or s.disk.get(file).version == NoVersion
      or (config.changedRead.contains(edit) and not(cached))
    val outcome = if (readError) ReadFailed else if (wrongCount) WrongCount else Pending
    s' = if (outcome != Pending) { ...s, phase: Done, reads: s.reads + 1, result: outcome }
      else { ...s, phase: if (s.checked + 1 == edits.length()) Writing else Checking,
        reads: s.reads + 1, checked: s.checked + 1, cached: s.cached.union(Set(file)) },
  }

  action write = all {
    s.phase == Writing,
    val file = files.nth(s.attempted)
    val transfer = if (file == config.failedFile) config.transfer else Saved
    val result = if (transfer != Saved) WriteFailed
      else if (s.attempted + 1 == files.length()) Updated else Pending
    s' = { ...s, attempted: s.attempted + 1,
      disk: s.disk.put(file, written(transfer, s.disk.get(file), onDisk(config.request, file))),
      phase: if (result != Pending) Done else Writing, result: result },
  }

  // The retry uses a new plan based on the bytes left on disk.
  action retry = all {
    s.phase == Done and config.request == Stable,
    s' = { ...s, scenario: StableFiles, phase: Checking, before: s.disk,
      cached: Set(), reads: 0, checked: 0, attempted: 0, result: Pending },
  }

  action advance(ignoreCachedReadFailure: bool): bool = match s.phase {
    | Checking => check(ignoreCachedReadFailure)
    | Writing => write
    | _ => all { false, s' = s }
  }

  pure val cases = Set(StableFiles, DevCrlf, InvalidRequest, NoFinalMatch, DuplicateCargoMatch,
    FailedCachedRead, ChangedCachedRead, ThirdWriteRefused, ThirdWriteTruncated,
    FourthWritePrefix, FullLastWriteError, LastWriteLostTail)

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else advance(false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false)
  action devCrlfStep = scenarioStep(DevCrlf)
  action failedCachedReadStep = scenarioStep(FailedCachedRead)
  action changedCachedReadStep = scenarioStep(ChangedCachedRead)
  action thirdWriteRefusedStep = scenarioStep(ThirdWriteRefused)
  action thirdWriteTruncatedStep = scenarioStep(ThirdWriteTruncated)
  action fullLastWriteErrorStep = scenarioStep(FullLastWriteError)
  action lostTailStep = scenarioStep(LastWriteLostTail)
  action retryAfterRefusalStep = if (s.phase == Done and s.scenario == ThirdWriteRefused) retry
    else scenarioStep(ThirdWriteRefused)
  action retryAfterTailLossStep = if (s.phase == Done and s.scenario == LastWriteLostTail) retry
    else scenarioStep(LastWriteLostTail)
  action usesCachedReadStep = if (s.phase == Idle) begin(FailedCachedRead) else advance(true)

  val Safety = all {
    s.checked <= s.reads and s.reads <= edits.length() and s.attempted <= files.length(),
    s.attempted > 0 implies s.checked == edits.length(),
    (s.phase == Done) iff s.result != Pending,
    files.indices().filter(i => i >= s.attempted).forall(i =>
      s.disk.get(files.nth(i)) == s.before.get(files.nth(i))),
    edits.indices().filter(i => i < s.checked).forall(i => not(config.badRead.contains(edits.nth(i)))),
    (s.result == Updated) implies (s.attempted == files.length() and allFiles.forall(file =>
      s.disk.get(file).version == onDisk(config.request, file) and not(s.disk.get(file).crlf))),
  }
}
