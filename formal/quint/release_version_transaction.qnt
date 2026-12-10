// A checkout lock covers preparation, staging and replacement. The file
// map contains complete pathname images, independent of the old inodes.
module ReleaseVersionTransaction {
  type File = CargoManifest | PythonManifest | CargoLock | PythonLock
  type Request = Stable | Dev
  type Image = Original | StableVersion | CargoDev | PythonDev
  type Phase = Idle | Validating | Opening | Marking | Discarding | Staging | Installing | Cleaning | Removing
  type Outcome = Pending | InvalidMetadata | StageConflict | TransferFailed | Interrupted | Updated
  type Directory = Missing | Empty | Marked | Foreign
  type State = { phase: Phase, attempts: int, request: Request, result: Outcome,
    disk: File -> Image, before: File -> Image, staged: int, installed: int, busy: bool,
    directory: Directory, drafts: int }

  var s: State
  pure val order = [CargoManifest, PythonManifest, CargoLock, PythonLock]
  pure val files = order.indices().map(i => order.nth(i))
  pure val original = files.mapBy(_ => Original)
  pure val initial: State = { phase: Idle, attempts: 0, request: Stable, result: Pending,
    disk: original, before: original, staged: 0, installed: 0, busy: false,
    directory: Missing, drafts: 0 }
  action init = s' = initial
  action foreignStage = all {
    s.phase == Idle and s.attempts == 0 and s.directory == Missing,
    s' = { ...s, directory: Foreign },
  }

  pure def draft(request: Request, file: File): Image =
    if (request == Stable) StableVersion
    else if (Set(PythonManifest, PythonLock).contains(file)) PythonDev else CargoDev

  action begin(request: Request): bool = all {
    s.phase == Idle and s.attempts < 2,
    s' = { ...initial, phase: Validating, attempts: s.attempts + 1,
      request: request, disk: s.disk, before: s.disk, directory: s.directory, drafts: s.drafts },
  }

  action compete(bypassLock: bool): bool = all {
    s.phase != Idle and not(s.busy),
    val other = if (s.request == Stable) Dev else Stable
    s' = { ...s, busy: true, disk: if (bypassLock)
      s.disk.put(CargoManifest, draft(other, CargoManifest)) else s.disk },
  }

  action validate(accepted: bool): bool = all {
    s.phase == Validating,
    s' = if (accepted) { ...s, phase: Opening }
      else { ...s, phase: Idle, result: InvalidMetadata },
  }

  action open = all {
    s.phase == Opening,
    s' = match s.directory {
      | Missing => { ...s, phase: Marking, directory: Empty }
      | Empty => { ...s, phase: Marking }
      | Marked => { ...s, phase: Discarding }
      | Foreign => { ...s, phase: Idle, result: StageConflict }
    },
  }

  action mark = all {
    s.phase == Marking,
    s' = { ...s, phase: Discarding, directory: Marked },
  }

  action discardDraft = all {
    s.phase.in(Set(Discarding, Cleaning)) and s.drafts > 0,
    s' = { ...s, drafts: s.drafts - 1 },
  }

  action startStaging = all {
    s.phase == Discarding and s.drafts == 0,
    s' = { ...s, phase: Staging },
  }

  action transfer(complete: bool): bool = all {
    s.phase == Staging,
    val count = s.staged + 1
    s' = if (complete) { ...s, staged: count, drafts: s.drafts + 1,
        phase: if (count == order.length()) Installing else Staging }
      else { ...s, phase: Cleaning, drafts: s.drafts + 1, result: TransferFailed },
  }

  action replace = all {
    s.phase == Installing and s.installed < order.length(),
    val target = order.nth(s.installed)
    s' = { ...s, installed: s.installed + 1, drafts: s.drafts - 1,
      disk: s.disk.put(target, draft(s.request, target)) },
  }

  action stop = all {
    s.phase != Idle,
    s' = { ...s, phase: Idle, result: Interrupted },
  }

  action finishInstall = all {
    s.phase == Installing and s.installed == order.length(),
    s' = { ...s, phase: Cleaning, result: Updated },
  }

  action removeMarker = all {
    s.phase == Cleaning and s.drafts == 0,
    s' = { ...s, phase: Removing, directory: Empty },
  }

  action finish = all {
    s.phase == Removing,
    s' = { ...s, phase: Idle, directory: Missing },
  }

  action advance = match s.phase {
    | Idle => {
      nondet request = Set(Stable, Dev).oneOf()
      begin(request)
    }
    | Validating => {
      nondet accepted = Set(false, true).oneOf()
      validate(accepted)
    }
    | Opening => open
    | Marking => mark
    | Discarding => any { discardDraft, startStaging }
    | Staging => {
      nondet complete = Set(false, true).oneOf()
      transfer(complete)
    }
    | Installing => any { replace, finishInstall }
    | Cleaning => any { discardDraft, removeMarker }
    | Removing => finish
  }
  action step = any { advance, compete(false), stop, foreignStage }

  action continueUpdate = match s.phase {
    | Validating => validate(true)
    | Opening => open
    | Marking => mark
    | Discarding => if (s.drafts > 0) discardDraft else startStaging
    | Staging => transfer(true)
    | Installing => if (s.installed < order.length()) replace else finishInstall
    | Cleaning => if (s.drafts > 0) discardDraft else removeMarker
    | Removing => finish
    | Idle => s' = s
  }

  action retryAfterExitStep =
    if (s.phase == Idle) begin(Dev)
    else if (s.phase == Installing and s.installed == 1 and s.attempts == 1) stop
    else continueUpdate

  action concurrentStep =
    if (s.phase == Idle) begin(if (s.attempts == 0) Dev else Stable)
    else if (s.phase == Installing and s.installed == 1 and not(s.busy)) compete(false)
    else continueUpdate

  action interruptedReclaimStep =
    if (s.phase == Idle) begin(Dev)
    else if (s.phase == Installing and s.installed == 1 and s.attempts == 1) stop
    else if (s.phase == Discarding and s.drafts == 2 and s.attempts == 2) stop
    else continueUpdate

  action leavesStageStep =
    if (s.phase == Removing) s' = { ...s, phase: Idle }
    else retryAfterExitStep

  action bypassesLockStep =
    if (s.phase == Idle) begin(Dev)
    else if (s.phase == Installing and s.installed == 1 and not(s.busy)) compete(true)
    else continueUpdate

  val Safety = all {
    s.installed <= s.staged and s.staged <= order.length(),
    0 <= s.drafts and s.drafts <= order.length(),
    (s.directory != Marked) implies s.drafts == 0,
    (s.directory == Foreign) implies s.installed == 0,
    (s.phase.in(Set(Staging, Installing))) implies s.drafts == s.staged - s.installed,
    (s.installed > 0) implies s.staged == order.length(),
    (s.result == Updated) implies s.installed == order.length(),
    (s.phase == Idle and s.result.in(Set(Updated, TransferFailed))) implies s.directory == Missing,
    (s.result.in(Set(InvalidMetadata, TransferFailed))) implies s.installed == 0,
    order.indices().forall(i => {
      val file = order.nth(i)
      s.disk.get(file) == (if (i < s.installed) draft(s.request, file) else s.before.get(file))
    }),
  }
}
