// The CLI stages wheels only after the standalone packager returns successfully.
// A failed copy can leave a truncated destination and does not roll back the prefix.
module ReleaseWheelStage {
  type Wheel = Alpha | Beta | Gamma | Spare
  type File = Absent | Directory | Previous(int) | Copied(int)
  type Fault = NoFault | MissingSource | SourceDirectory | EmptySource | TransferAfter(int)
  type Issue = SourceMissing | SourceIsDirectory | DestinationIsDirectory | TransferError
  type Failure = { wheel: Wheel, issue: Issue }
  type Result = Pending | Staged | ArchiveFailed | WheelFailed(Failure)
  type Archive = ArchivePending | RetainedPrior | PartialArchive | LateArchiveError | ArchiveReady
  type Phase = Idle | BuildingArchive | Copying | Done
  type Scenario = Empty | All | UnchangedArchive | FailedBody | FailedClose | DisappearingSource |
    SourceDirectoryCase | DestinationDirectoryCase | EmptySourceCase | Interrupted | Reordered | ZeroWritten | FullWritten
  type Config = { archive: Archive, order: List[Wheel], faultWheel: Wheel, fault: Fault, directory: bool }
  type Copy = { file: File, result: Result }
  type State = { scenario: Scenario, phase: Phase, archive: Archive, scanned: bool,
    completed: List[Wheel], files: Wheel -> File, result: Result }

  var s: State
  pure val wheelNames = Set(Alpha, Beta, Gamma, Spare)
  pure val normal: Config = { archive: ArchiveReady, order: [Alpha, Beta, Gamma],
    faultWheel: Gamma, fault: NoFault, directory: false }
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
  }

  pure def prior(i: Config): Wheel -> File = wheelNames.mapBy(wheel =>
    if (wheel == Beta and i.directory) Directory
    else if (wheel.in(Set(Gamma, Spare))) Previous(15) else Absent)

  pure def payloadSize(i: Config, wheel: Wheel): int =
    if (wheel == i.faultWheel and i.fault == EmptySource) 0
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
      | _ => { file: Copied(payload), result: Pending }
    }
  }

  val spec = config(s.scenario)
  val attempted = match s.result {
    | WheelFailed(failure) => s.completed.append(failure.wheel)
    | _ => s.completed
  }

  action init = s' = { scenario: Empty, phase: Idle, archive: ArchivePending,
    scanned: false, completed: [], files: prior(config(Empty)), result: Pending }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle,
    s' = { ...s, scenario: scenario, phase: BuildingArchive, files: prior(config(scenario)) },
  }

  action buildArchive(ignoreError: bool): bool = all {
    s.phase == BuildingArchive,
    s' = if (spec.archive != ArchiveReady and not(ignoreError))
      { ...s, phase: Done, archive: spec.archive, result: ArchiveFailed }
    else if (spec.order == []) { ...s, phase: Done, archive: spec.archive, scanned: true, result: Staged }
    else { ...s, phase: Copying, archive: spec.archive, scanned: true },
  }

  action copyNext = all {
    s.phase == Copying,
    val index = s.completed.length()
    val wheel = spec.order.nth(index)
    val copied = copy(spec, wheel, s.files.get(wheel))
    val files = s.files.put(wheel, copied.file)
    s' = if (copied.result != Pending) { ...s, phase: Done, files: files, result: copied.result }
    else if (index + 1 == spec.order.length())
      { ...s, phase: Done, files: files, completed: s.completed.append(wheel), result: Staged }
    else { ...s, files: files, completed: s.completed.append(wheel) },
  }

  action advance(ignoreError: bool): bool = match s.phase {
    | BuildingArchive => buildArchive(ignoreError)
    | Copying => copyNext
    | _ => s' = s
  }

  pure val cases = Set(Empty, All, UnchangedArchive, FailedBody, FailedClose, DisappearingSource,
    SourceDirectoryCase, DestinationDirectoryCase, EmptySourceCase, Interrupted, Reordered, ZeroWritten, FullWritten)

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else advance(false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false)
  action allWheelsStep = scenarioStep(All)
  action failedArchiveCloseStep = scenarioStep(FailedClose)
  action interruptedWheelStep = scenarioStep(Interrupted)
  action reorderedWheelsStep = scenarioStep(Reordered)
  action fullWheelWithErrorStep = scenarioStep(FullWritten)
  action stageAfterArchiveErrorStep = if (s.phase == Idle) begin(FailedClose) else advance(true)

  val Safety = all {
    (s.phase == Done) iff s.result != Pending,
    s.scanned iff s.archive == ArchiveReady,
    attempted.length() <= spec.order.length(),
    attempted == spec.order.slice(0, attempted.length()),
    not(s.scanned) implies (attempted == [] and s.files == prior(spec)),
    (s.result == Staged) implies (s.completed == spec.order and s.archive == ArchiveReady),
    s.completed.indices().forall(i => {
      val wheel = s.completed.nth(i)
      s.files.get(wheel) == Copied(payloadSize(spec, wheel))
    }),
    wheelNames.forall(wheel => not(attempted.indices().exists(i => attempted.nth(i) == wheel))
      implies s.files.get(wheel) == prior(spec).get(wheel)),
    match s.result {
      | WheelFailed(failure) => {
        val expected = copy(spec, failure.wheel, prior(spec).get(failure.wheel))
        s.result == expected.result and s.files.get(failure.wheel) == expected.file
      }
      | _ => true
    },
  }
}
