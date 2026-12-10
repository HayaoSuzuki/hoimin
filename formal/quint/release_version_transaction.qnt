// A checkout lock covers preparation, staging and replacement. The file
// map contains complete pathname images, independent of the old inodes.
module ReleaseVersionTransaction {
  type File = CargoManifest | PythonManifest | CargoLock | PythonLock
  type Request = Stable | Dev
  type Image = Original | StableVersion | CargoDev | PythonDev
  type Phase = Idle | Validating | Staging | Installing
  type Outcome = Pending | InvalidMetadata | TransferFailed | Interrupted | Updated
  type State = { phase: Phase, attempts: int, request: Request, result: Outcome,
    disk: File -> Image, before: File -> Image, staged: int, installed: int, busy: bool }

  var s: State
  pure val order = [CargoManifest, PythonManifest, CargoLock, PythonLock]
  pure val files = order.indices().map(i => order.nth(i))
  pure val original = files.mapBy(_ => Original)
  pure val initial: State = { phase: Idle, attempts: 0, request: Stable, result: Pending,
    disk: original, before: original, staged: 0, installed: 0, busy: false }
  action init = s' = initial

  pure def draft(request: Request, file: File): Image =
    if (request == Stable) StableVersion
    else if (Set(PythonManifest, PythonLock).contains(file)) PythonDev else CargoDev

  action begin(request: Request): bool = all {
    s.phase == Idle and s.attempts < 2,
    s' = { ...initial, phase: Validating, attempts: s.attempts + 1,
      request: request, disk: s.disk, before: s.disk },
  }

  action compete(bypassLock: bool): bool = all {
    s.phase != Idle and not(s.busy),
    val other = if (s.request == Stable) Dev else Stable
    s' = { ...s, busy: true, disk: if (bypassLock)
      s.disk.put(CargoManifest, draft(other, CargoManifest)) else s.disk },
  }

  action validate(accepted: bool): bool = all {
    s.phase == Validating,
    s' = if (accepted) { ...s, phase: Staging }
      else { ...s, phase: Idle, result: InvalidMetadata },
  }

  action transfer(complete: bool): bool = all {
    s.phase == Staging,
    val count = s.staged + 1
    s' = if (complete) { ...s, staged: count,
        phase: if (count == order.length()) Installing else Staging }
      else { ...s, phase: Idle, result: TransferFailed },
  }

  action replace = all {
    s.phase == Installing and s.installed < order.length(),
    val target = order.nth(s.installed)
    s' = { ...s, installed: s.installed + 1, disk: s.disk.put(target, draft(s.request, target)) },
  }

  action stop = all {
    s.phase == Installing,
    s' = { ...s, phase: Idle, result: Interrupted },
  }

  action finish = all {
    s.phase == Installing and s.installed == order.length(),
    s' = { ...s, phase: Idle, result: Updated },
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
    | Staging => {
      nondet complete = Set(false, true).oneOf()
      transfer(complete)
    }
    | Installing => any { replace, stop, finish }
  }
  action step = any { advance, compete(false) }

  action continueUpdate = match s.phase {
    | Validating => validate(true)
    | Staging => transfer(true)
    | Installing => if (s.installed < order.length()) replace else finish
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

  action bypassesLockStep =
    if (s.phase == Idle) begin(Dev)
    else if (s.phase == Installing and s.installed == 1 and not(s.busy)) compete(true)
    else continueUpdate

  val Safety = all {
    s.installed <= s.staged and s.staged <= order.length(),
    (s.installed > 0) implies s.staged == order.length(),
    (s.result == Updated) implies s.installed == order.length(),
    (s.result.in(Set(InvalidMetadata, TransferFailed))) implies s.installed == 0,
    order.indices().forall(i => {
      val file = order.nth(i)
      s.disk.get(file) == (if (i < s.installed) draft(s.request, file) else s.before.get(file))
    }),
  }
}
