// The write phase consumes drafts keyed by pathname and stores each draft
// in the file object to which its pathname resolves.
module ReleaseVersionIdentity {
  type File = CargoManifest | PythonManifest | CargoLock | PythonLock
  type Layout = Distinct | ManifestAndUv | BothLocks | ThreePaths
  type Transfer = Saved | Refused | Truncated | SavedThenFailed
  type Image = Original | DraftFrom(File) | Empty
  type Phase = Idle | Writing | Done
  type Result = Pending | Updated | WriteFailed
  type Scenario = Independent | SharedSuccess | SharedEarlyRefusal | SharedLateRefusal |
    SharedTruncate | SharedFullWriteError | ThreeNames
  type Inputs = { layout: Layout, failure: File, transfer: Transfer }
  type State = { scenario: Scenario, phase: Phase, disk: File -> Image, attempted: int, result: Result }

  var s: State
  pure val order = [CargoManifest, PythonManifest, CargoLock, PythonLock]
  pure val files = order.indices().map(i => order.nth(i))
  pure val normal: Inputs = { layout: Distinct, failure: PythonLock, transfer: Saved }

  pure def inputs(scenario: Scenario): Inputs = match scenario {
    | Independent => normal
    | SharedSuccess => { ...normal, layout: ManifestAndUv }
    | SharedEarlyRefusal => { ...normal, layout: ManifestAndUv, failure: PythonManifest, transfer: Refused }
    | SharedLateRefusal => { ...normal, layout: ManifestAndUv, transfer: Refused }
    | SharedTruncate => { ...normal, layout: ManifestAndUv, transfer: Truncated }
    | SharedFullWriteError => { ...normal, layout: BothLocks, transfer: SavedThenFailed }
    | ThreeNames => { ...normal, layout: ThreePaths }
  }

  pure def objectFor(layout: Layout, path: File): File = match layout {
    | Distinct => path
    | ManifestAndUv => if (path == PythonLock) CargoManifest else path
    | BothLocks => if (path == PythonLock) CargoLock else path
    | ThreePaths => if (path.in(Set(PythonManifest, PythonLock))) CargoManifest else path
  }

  pure def transferFor(spec: Inputs, path: File): Transfer =
    if (path == spec.failure) spec.transfer else Saved

  pure def imageAfter(transfer: Transfer, writer: File, previous: Image): Image = match transfer {
    | Saved => DraftFrom(writer)
    | SavedThenFailed => DraftFrom(writer)
    | Refused => previous
    | Truncated => Empty
  }

  val spec = inputs(s.scenario)
  def visible(path: File): Image = s.disk.get(objectFor(spec.layout, path))

  action init = s' = { scenario: Independent, phase: Idle, disk: files.mapBy(_ => Original),
    attempted: 0, result: Pending }

  action start(scenario: Scenario): bool = all {
    s.phase == Idle,
    s' = { ...s, scenario: scenario, phase: Writing },
  }

  action write(ignoreIdentity: bool): bool = all {
    s.phase == Writing,
    val file = order.nth(s.attempted)
    val object = if (ignoreIdentity) file else objectFor(spec.layout, file)
    val transfer = transferFor(spec, file)
    val outcome = if (transfer != Saved) WriteFailed
      else if (s.attempted + 1 == order.length()) Updated else Pending
    s' = { ...s, disk: s.disk.put(object, imageAfter(transfer, file, s.disk.get(object))),
      attempted: s.attempted + 1, result: outcome, phase: if (outcome == Pending) Writing else Done },
  }

  pure val scenarios = Set(Independent, SharedSuccess, SharedEarlyRefusal,
    SharedLateRefusal, SharedTruncate, SharedFullWriteError, ThreeNames)

  action step = if (s.phase == Idle) {
    nondet scenario = scenarios.oneOf()
    start(scenario)
  } else write(false)

  action use(scenario: Scenario): bool = if (s.phase == Idle) start(scenario) else write(false)
  action sharedSuccessStep = use(SharedSuccess)
  action sharedEarlyRefusalStep = use(SharedEarlyRefusal)
  action sharedTruncateStep = use(SharedTruncate)
  action sharedFullWriteErrorStep = use(SharedFullWriteError)
  action threeNamesStep = use(ThreeNames)
  action writesOnlyThroughCurrentNameStep = if (s.phase == Idle) start(SharedSuccess) else write(true)

  pure def finalImage(spec: Inputs, object: File, attempted: int): Image =
    order.slice(0, attempted).foldl(Original, (image, writer) =>
      if (objectFor(spec.layout, writer) == object) imageAfter(transferFor(spec, writer), writer, image)
      else image)

  val Safety = all {
    s.attempted <= order.length(),
    (s.phase == Done) iff s.result != Pending,
    (s.result == Updated) implies s.attempted == order.length(),
    files.forall(path => visible(path) == finalImage(spec, objectFor(spec.layout, path), s.attempted)),
  }
}
