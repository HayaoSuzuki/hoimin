// The CLI stages wheels only after the standalone packager returns successfully.
// A failed transfer or installation preserves that wheel's previous bytes.
module ReleaseWheelStage {
  type Wheel = Alpha | Beta | Gamma | Spare
  type File = Absent | Directory | Previous(int) | Copied(int) | Changed(int)
  type Fault = NoFault | MissingSource | SourceDirectory | EmptySource | TransferAfter(int) |
    ShortCopy(int) | SameSizeChange
  type Issue = SourceMissing | SourceIsDirectory | DestinationIsDirectory | TransferError | ContentChanged
  type Failure = { wheel: Wheel, issue: Issue }
  type Result = Pending | Staged | ArchiveFailed | WheelFailed(Failure)
  type Validation = ValidationSkipped | WrongWheelCount | ExtraAsset | UnreadableWheel | ReportMismatch | EmptyAsset | ManifestReady
  type Archive = ArchivePending | RetainedPrior | PartialArchive | LateArchiveError | ArchiveReady
  type Phase = Idle | BuildingArchive | Copying | Done
  type Scenario = Empty | All | UnchangedArchive | FailedBody | FailedClose | DisappearingSource |
    SourceDirectoryCase | DestinationDirectoryCase | EmptySourceCase | Interrupted | Reordered | ZeroWritten | FullWritten |
    ShortCopyCase | SameSizeChangeCase | Rebuilt | DroppedFailedWheel | NoMatchesOnRetry | InterruptedAgain | GoneOnRetry | RejectedRetry | IncompleteRetryArchive |
    OnlyPartialWheel | OnlyEmptyWheel | OnlyFullWheelWithError | OnlyMatchingDirectory | ReplacementOnRetry | RepairOnRetry
  type Config = { archive: Archive, order: List[Wheel], faultWheel: Wheel, fault: Fault, directory: bool, rebuilt: bool,
    clean: bool }
  type Copy = { file: File, result: Result }
  type State = { scenario: Scenario, phase: Phase, archive: Archive, archiveResult: Archive, scanned: bool,
    completed: List[Wheel], files: Wheel -> File, result: Result, retried: bool,
    priorFiles: Wheel -> File, priorArchive: Archive }

  var s: State
  pure val wheelNames = Set(Alpha, Beta, Gamma, Spare)
  pure val normal: Config = { archive: ArchiveReady, order: [Alpha, Beta, Gamma],
    faultWheel: Gamma, fault: NoFault, directory: false, rebuilt: false, clean: false }
  pure val rebuild: Config = { ...normal, order: [Gamma, Alpha, Beta], rebuilt: true }
  pure val linuxOnly: Config = { ...normal, clean: true, order: [Gamma] }
  pure def config(scenario: Scenario): Config = match scenario {
    | Empty => { ...normal, order: [] }
    | All => { ...normal, order: [Gamma, Alpha, Beta] }
    | UnchangedArchive => { ...normal, archive: RetainedPrior }
    | FailedBody => { ...normal, archive: PartialArchive }
    | FailedClose => { ...normal, archive: LateArchiveError }
    | DisappearingSource => { ...normal, order: [Alpha, Gamma, Beta], fault: MissingSource }
    | SourceDirectoryCase => { ...normal, faultWheel: Beta, fault: SourceDirectory }
    | DestinationDirectoryCase => { ...normal, directory: true }
    | EmptySourceCase => { ...normal, order: [Gamma], fault: EmptySource }
    | Interrupted => { ...normal, order: [Alpha, Gamma, Beta], fault: TransferAfter(4) }
    | Reordered => { ...normal, order: [Beta, Gamma, Alpha], fault: TransferAfter(4) }
    | ZeroWritten => { ...normal, faultWheel: Alpha, fault: TransferAfter(0) }
    | FullWritten => { ...normal, order: [Alpha, Beta], faultWheel: Beta, fault: TransferAfter(128) }
    | ShortCopyCase => { ...normal, order: [Alpha, Gamma, Beta], fault: ShortCopy(4) }
    | SameSizeChangeCase => { ...normal, order: [Alpha, Gamma, Beta], fault: SameSizeChange }
    | Rebuilt => rebuild
    | DroppedFailedWheel => { ...rebuild, order: [Spare, Beta] }
    | NoMatchesOnRetry => { ...rebuild, order: [] }
    | InterruptedAgain => { ...rebuild, order: [Beta, Gamma, Alpha], fault: TransferAfter(2) }
    | GoneOnRetry => { ...rebuild, order: [Gamma, Beta], fault: MissingSource }
    | RejectedRetry => { ...rebuild, archive: RetainedPrior }
    | IncompleteRetryArchive => { ...rebuild, archive: PartialArchive }
    | OnlyPartialWheel => { ...linuxOnly, fault: TransferAfter(4) }
    | OnlyEmptyWheel => { ...linuxOnly, fault: EmptySource }
    | OnlyFullWheelWithError => { ...linuxOnly, fault: TransferAfter(128) }
    | OnlyMatchingDirectory => { ...normal, clean: true, order: [], directory: true }
    | ReplacementOnRetry => { ...rebuild, order: [Alpha] }
    | RepairOnRetry => { ...rebuild, order: [Gamma] }
  }

  pure def prior(i: Config): Wheel -> File = wheelNames.mapBy(wheel =>
    if (wheel == Beta and i.directory) Directory
    else if (i.clean) Absent
    else if (wheel.in(Set(Gamma, Spare))) Previous(15) else Absent)

  pure def payloadSize(i: Config, wheel: Wheel): int =
    if (wheel == i.faultWheel and i.fault == EmptySource) 0
    else if (i.rebuilt) (if (wheel == Beta) 11 else 12)
    else if (wheel == Beta) 15 else 16

  pure def copy(i: Config, wheel: Wheel, before: File): Copy = {
    val fault = if (wheel == i.faultWheel) i.fault else NoFault
    val payload = payloadSize(i, wheel)
    if (fault == MissingSource) { file: before, result: WheelFailed({ wheel: wheel, issue: SourceMissing }) }
    else if (fault == SourceDirectory) { file: before, result: WheelFailed({ wheel: wheel, issue: SourceIsDirectory }) }
    else if (before == Directory) { file: before, result: WheelFailed({ wheel: wheel, issue: DestinationIsDirectory }) }
    else match fault {
      | TransferAfter(count) => { file: Copied(if (count < payload) count else payload),
          result: WheelFailed({ wheel: wheel, issue: TransferError }) }
      | ShortCopy(count) => { file: Copied(count), result: Pending }
      | SameSizeChange => { file: Changed(payload), result: Pending }
      | _ => { file: Copied(payload), result: Pending }
    }
  }

  pure def stage(i: Config, wheel: Wheel, before: File): Copy = {
    val candidate = copy(i, wheel, Absent)
    if (candidate.result != Pending) { ...candidate, file: before }
    else if (candidate.file != Copied(payloadSize(i, wheel)))
      { file: before, result: WheelFailed({ wheel: wheel, issue: ContentChanged }) }
    else if (before == Directory) { file: before, result: WheelFailed({ wheel: wheel, issue: DestinationIsDirectory }) }
    else candidate
  }

  val spec = config(s.scenario)
  val attempted = match s.result {
    | WheelFailed(failure) => s.completed.append(failure.wheel)
    | _ => s.completed
  }

  // Other platform outputs are already complete. The report match is an
  // observation of actual bytes, which the wheel staging state stores by size.
  pure def validateStage(state: State, compatible: Set[Wheel], reportWheel: Wheel, reportMatches: bool): Validation = {
    val present = wheelNames.filter(wheel => state.files.get(wheel) != Absent)
    val selected = present.intersect(compatible)
    if (state.result != Staged) ValidationSkipped
    else if (selected.size() != 1) WrongWheelCount
    else if (present != selected) ExtraAsset
    else if (selected.exists(wheel => state.files.get(wheel) == Directory)) UnreadableWheel
    else if (selected != Set(reportWheel) or not(reportMatches)) ReportMismatch
    else if (state.files.get(reportWheel).in(Set(Copied(0), Previous(0)))) EmptyAsset
    else ManifestReady
  }

  action init = s' = { scenario: Empty, phase: Idle, archive: RetainedPrior, archiveResult: ArchivePending,
    scanned: false, completed: [], files: prior(config(Empty)), result: Pending,
    retried: false, priorFiles: prior(config(Empty)), priorArchive: RetainedPrior }

  // Each attempt takes its own baseline. A retry retains published files
  // and the archive, but inherits no progress through the new glob.
  pure def startAttempt(previous: State, scenario: Scenario): State = {
    val retrying = previous.phase == Done
    val files = if (retrying) previous.files else prior(config(scenario))
    { ...previous, scenario: scenario, phase: BuildingArchive, archiveResult: ArchivePending,
      scanned: false, completed: [], result: Pending, retried: retrying,
      priorArchive: previous.archive, priorFiles: files, files: files }
  }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle, s' = startAttempt(s, scenario),
  }

  action buildArchive(ignoreError: bool): bool = all {
    s.phase == BuildingArchive,
    val output = if (spec.archive == ArchiveReady) ArchiveReady else s.archive
    val built = { ...s, archive: output, archiveResult: spec.archive }
    s' = if (spec.archive != ArchiveReady and not(ignoreError))
      { ...built, phase: Done, result: ArchiveFailed }
    else if (spec.order == []) { ...built, phase: Done, scanned: true, result: Staged }
    else { ...built, phase: Copying, scanned: true },
  }

  action copyNextWith(staged: bool): bool = all {
    s.phase == Copying,
    val index = s.completed.length()
    val wheel = spec.order.nth(index)
    val before = s.files.get(wheel)
    val copied = if (staged) stage(spec, wheel, before) else copy(spec, wheel, before)
    val files = s.files.put(wheel, copied.file)
    s' = if (copied.result != Pending) { ...s, phase: Done, files: files, result: copied.result }
    else if (index + 1 == spec.order.length())
      { ...s, phase: Done, files: files, completed: s.completed.append(wheel), result: Staged }
    else { ...s, files: files, completed: s.completed.append(wheel) },
  }

  action copyNext = copyNextWith(true)

  action advance(ignoreError: bool): bool = match s.phase {
    | BuildingArchive => buildArchive(ignoreError)
    | Copying => copyNext
    | _ => s' = s
  }

  pure val cases = Set(Empty, All, UnchangedArchive, FailedBody, FailedClose, DisappearingSource,
    SourceDirectoryCase, DestinationDirectoryCase, EmptySourceCase, Interrupted, Reordered, ZeroWritten, FullWritten,
    ShortCopyCase, SameSizeChangeCase)
  pure val retries = Set(Rebuilt, DroppedFailedWheel, NoMatchesOnRetry, InterruptedAgain, GoneOnRetry,
    RejectedRetry, IncompleteRetryArchive)

  val canRetry = s.phase == Done and s.result != Staged and not(s.retried)

  action restart(scenario: Scenario): bool = all {
    canRetry, s' = startAttempt(s, scenario),
  }

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else if (canRetry) {
    nondet scenario = retries.oneOf()
    restart(scenario)
  } else advance(false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false)
  action allWheelsStep = scenarioStep(All)
  action failedArchiveCloseStep = scenarioStep(FailedClose)
  action interruptedWheelStep = scenarioStep(Interrupted)
  action reorderedWheelsStep = scenarioStep(Reordered)
  action fullWheelWithErrorStep = scenarioStep(FullWritten)
  action shortCopyStep = scenarioStep(ShortCopyCase)
  action changedCopyStep = scenarioStep(SameSizeChangeCase)
  action retryStep(initial: Scenario, rebuilt: Scenario): bool =
    if (s.phase == Idle) begin(initial)
    else if (canRetry) restart(rebuilt)
    else advance(false)
  action retryRebuildStep = retryStep(Interrupted, Rebuilt)
  action retryDroppedWheelStep = retryStep(Interrupted, DroppedFailedWheel)
  action retryRejectedStep = retryStep(Interrupted, RejectedRetry)
  action stageAfterArchiveErrorStep = if (s.phase == Idle) begin(FailedClose) else advance(true)
  action copiesDirectlyStep = if (s.phase == Copying) copyNextWith(false) else interruptedWheelStep
  action trustsChangedCopyStep = if (s.phase == Copying) copyNextWith(false) else changedCopyStep

  // Classify a reported failure from the input fault and the old file.
  // Replaying stage here would also repeat a wrong choice of error.
  pure def explainsFailure(i: Config, failure: Failure, before: File): bool = {
    val fault = if (failure.wheel == i.faultWheel) i.fault else NoFault
    val installation = before == Directory and failure.issue == DestinationIsDirectory
    match fault {
      | MissingSource => failure.issue == SourceMissing
      | SourceDirectory => failure.issue == SourceIsDirectory
      | TransferAfter(_) => failure.issue == TransferError
      | SameSizeChange => failure.issue == ContentChanged
      | ShortCopy(n) => if (n == payloadSize(i, failure.wheel)) installation
                        else failure.issue == ContentChanged
      | _ => installation
    }
  }

  val archiveSafety = all {
    s.scanned iff s.archiveResult == ArchiveReady,
    if (s.archiveResult == ArchiveReady) s.archive == ArchiveReady
    else s.archive == s.priorArchive,
    not(s.scanned) implies (attempted == [] and s.files == s.priorFiles),
  }
  val orderSafety = all {
    attempted.length() <= spec.order.length(),
    attempted == spec.order.slice(0, attempted.length()),
    (s.result == Staged) implies (s.completed == spec.order and s.archive == ArchiveReady),
  }
  val publicationSafety = all {
    s.completed.indices().forall(i => {
      val wheel = s.completed.nth(i)
      s.files.get(wheel) == Copied(payloadSize(spec, wheel))
    }),
    wheelNames.forall(wheel => not(attempted.indices().exists(i => attempted.nth(i) == wheel))
      implies s.files.get(wheel) == s.priorFiles.get(wheel)),
    match s.result {
      | WheelFailed(failure) => {
        val before = s.priorFiles.get(failure.wheel)
        explainsFailure(spec, failure, before) and s.files.get(failure.wheel) == before
      }
      | _ => true
    },
  }
  val Safety = all {
    (s.phase == Done) iff s.result != Pending,
    archiveSafety, orderSafety, publicationSafety,
  }
}
