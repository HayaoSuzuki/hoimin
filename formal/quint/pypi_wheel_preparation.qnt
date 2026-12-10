// Direct preparation creates its own output only after the full batch passes.
// Within the outer stage call that output is inside a temporary directory.
module PypiWheelPreparation {
  type Wheel = Macos | Manylinux | Windows
  type Directory = Absent | Foreign | Claimed
  type File = Missing | Prefix(int) | Complete | Changed
  type Fault = NoFault | SourceGone | TransferAfter(int) | SourceChanged
  type Validation = Valid | BadDigest | BadMetadata
  type Result = Pending | DigestFailed | MetadataFailed | Exists | CreateFailed | SourceMissing | CopyFailed |
    CopyDigestFailed | Prepared
  type Phase = Idle | Validating | Creating | Copying | Checking | Done
  type Scenario = Canonical | Occupied | InvalidWithOccupiedOutput | InvalidMetadata | RefusedClaim |
    MissingFirst | EmptyFirst | PartialSecond | ErrorAfterFullLast | ChangedAfterValidation
  type Config = { validation: Validation, before: Directory, mkdirOK: bool, wheel: Wheel, fault: Fault }
  type State = { scenario: Scenario, phase: Phase, result: Result, directory: Directory, before: Directory,
    files: Wheel -> File, priorFiles: Wheel -> File, attempted: List[Wheel], completed: List[Wheel],
    claimAttempted: bool, retried: bool }

  var s: State
  pure val names = Set(Macos, Manylinux, Windows)
  pure val inventory = [Macos, Manylinux, Windows]
  pure val empty = names.mapBy(_ => Missing)
  pure val normal: Config = { validation: Valid, before: Absent, mkdirOK: true, wheel: Macos, fault: NoFault }

  pure def config(scenario: Scenario): Config = match scenario {
    | Canonical => normal
    | Occupied => { ...normal, before: Foreign }
    | InvalidWithOccupiedOutput => { ...normal, validation: BadDigest, before: Foreign }
    | InvalidMetadata => { ...normal, validation: BadMetadata }
    | RefusedClaim => { ...normal, mkdirOK: false }
    | MissingFirst => { ...normal, fault: SourceGone }
    | EmptyFirst => { ...normal, fault: TransferAfter(0) }
    | PartialSecond => { ...normal, wheel: Manylinux, fault: TransferAfter(17) }
    | ErrorAfterFullLast => { ...normal, wheel: Windows, fault: TransferAfter(1000000) }
    | ChangedAfterValidation => { ...normal, wheel: Windows, fault: SourceChanged }
  }

  val spec = if (not(s.retried)) config(s.scenario)
    else if (s.scenario == ChangedAfterValidation) { ...normal, validation: BadDigest }
    else normal

  action init = s' = { scenario: Canonical, phase: Idle, result: Pending, directory: Absent, before: Absent,
    files: empty, priorFiles: empty, attempted: [], completed: [], claimAttempted: false, retried: false }

  action begin(scenario: Scenario): bool = all {
    s.phase == Idle,
    val before = config(scenario).before
    s' = { ...s, scenario: scenario, phase: Validating, directory: before, before: before },
  }

  action validate = all {
    s.phase == Validating,
    s' = match spec.validation {
      | Valid => { ...s, phase: Creating }
      | BadDigest => { ...s, phase: Done, result: DigestFailed }
      | BadMetadata => { ...s, phase: Done, result: MetadataFailed }
    },
  }

  action claim(reuseExisting: bool): bool = all {
    s.phase == Creating,
    val claiming = { ...s, claimAttempted: true }
    s' = if (s.directory != Absent and not(reuseExisting)) { ...claiming, phase: Done, result: Exists }
      else if (not(spec.mkdirOK)) { ...claiming, phase: Done, result: CreateFailed }
      else { ...claiming, phase: Copying, directory: Claimed },
  }

  action copyNextWith(discardOnFailure: bool): bool = all {
    s.phase == Copying,
    val wheel = inventory.nth(s.completed.length())
    val copying = { ...s, attempted: s.attempted.append(wheel) }
    val fault = if (wheel == spec.wheel) spec.fault else NoFault
    s' = match fault {
      | SourceGone => { ...copying, phase: Done, result: SourceMissing,
        directory: if (discardOnFailure) Absent else Claimed,
        files: if (discardOnFailure) empty else s.files }
      | TransferAfter(count) => { ...copying, phase: Done, result: CopyFailed,
        directory: if (discardOnFailure) Absent else Claimed,
        files: if (discardOnFailure) empty
          else s.files.put(wheel, if (count >= 1000000) Complete else Prefix(count)) }
      | _ => {
        val completed = s.completed.append(wheel)
        val copied = { ...copying, files: s.files.put(wheel, if (fault == SourceChanged) Changed else Complete),
          completed: completed }
        if (completed == inventory) { ...copied, phase: Checking } else copied
      }
    },
  }
  action copyNext = copyNextWith(true)

  action checkCopies(trustCopy: bool): bool = all {
    s.phase == Checking,
    s' = if (trustCopy or names.forall(wheel => s.files.get(wheel) == Complete))
      { ...s, phase: Done, result: Prepared }
    else { ...s, phase: Done, result: CopyDigestFailed, directory: Absent, files: empty },
  }

  action retry = all {
    s.phase == Done,
    not(s.retried),
    s' = { ...s, phase: Validating, result: Pending, before: s.directory, priorFiles: s.files,
      attempted: [], completed: [], claimAttempted: false, retried: true },
  }

  action advance(reuseExisting: bool, trustCopy: bool): bool = match s.phase {
    | Validating => validate
    | Creating => claim(reuseExisting)
    | Copying => copyNext
    | Checking => checkCopies(trustCopy)
    | _ => s' = s
  }

  pure val cases = Set(Canonical, Occupied, InvalidWithOccupiedOutput, InvalidMetadata, RefusedClaim,
    MissingFirst, EmptyFirst, PartialSecond, ErrorAfterFullLast, ChangedAfterValidation)

  action step = if (s.phase == Idle) {
    nondet scenario = cases.oneOf()
    begin(scenario)
  } else if (s.phase == Done and not(s.retried)) retry else advance(false, false)

  action scenarioStep(scenario: Scenario): bool = if (s.phase == Idle) begin(scenario) else advance(false, false)
  action canonicalStep = scenarioStep(Canonical)
  action invalidOccupiedStep = scenarioStep(InvalidWithOccupiedOutput)
  action partialCopyStep = scenarioStep(PartialSecond)
  action sameDirectoryRetryStep = if (s.phase == Idle) begin(PartialSecond)
    else if (s.phase == Done and not(s.retried)) retry else advance(false, false)
  action changedCopyStep = scenarioStep(ChangedAfterValidation)
  action acceptChangedCopyStep = if (s.phase == Idle) begin(ChangedAfterValidation) else advance(false, true)

  val Safety = all {
    (s.phase == Done) iff s.result != Pending,
    s.attempted.length() <= inventory.length(),
    s.attempted == inventory.slice(0, s.attempted.length()),
    s.completed == s.attempted.slice(0, s.completed.length()),
    s.result.in(Set(DigestFailed, MetadataFailed)) implies not(s.claimAttempted),
    (s.before != Absent or not(s.claimAttempted)) implies (s.directory == s.before and s.files == s.priorFiles),
    s.result.in(Set(Exists, CreateFailed)) implies s.attempted == [],
    (s.result == Prepared) implies s.directory == Claimed and s.completed == inventory
      and names.forall(wheel => s.files.get(wheel) == Complete),
    s.result.in(Set(CopyFailed, SourceMissing, CopyDigestFailed))
      implies s.directory == Absent and s.files == empty,
    names.forall(wheel => not(s.attempted.indices().exists(i => s.attempted.nth(i) == wheel))
      implies s.files.get(wheel) == s.priorFiles.get(wheel)),
  }
}
