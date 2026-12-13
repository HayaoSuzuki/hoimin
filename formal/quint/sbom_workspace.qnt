// The first Cargo process can remain live after its capture driver exits.
module SbomWorkspace {
  type Child = Dormant | Running | Finished
  type Lock = Original | Stamped | Corrupted
  type Published = Absent | Captured(Lock)
  type State = { child: Child, exited: bool, checkout: Lock, oldWorkspace: Lock,
    checkoutSidecar: bool, report: Published }

  var s: State
  action init = s' = { child: Dormant, exited: false, checkout: Original,
    oldWorkspace: Original, checkoutSidecar: false, report: Absent }

  action begin = all {
    s.child == Dormant,
    s' = { ...s, child: Running },
  }

  action exitDriver = all {
    s.child != Dormant and not(s.exited),
    s' = { ...s, exited: true },
  }

  action stamp = all {
    s.exited and s.checkout == Original,
    s' = { ...s, checkout: Stamped },
  }

  action finishCargo(sharedWorkspace: bool): bool = all {
    s.child == Running,
    s' = if (sharedWorkspace) { ...s, child: Finished, checkout: Corrupted, checkoutSidecar: true }
      else { ...s, child: Finished, oldWorkspace: Corrupted },
  }

  action publishRetry = all {
    s.checkout == Stamped,
    s' = { ...s, report: Captured(s.checkout) },
  }

  action step = any { begin, exitDriver, stamp, finishCargo(false), publishRetry, s' = s }

  action lateCargoStep = if (s.child == Dormant) begin
    else if (not(s.exited)) exitDriver
    else if (s.checkout == Original) stamp
    else if (s.report == Absent) publishRetry
    else if (s.child == Running) finishCargo(false)
    else s' = s

  action sharedCheckoutStep = if (s.checkout == Stamped) finishCargo(true) else lateCargoStep

  val Safety = all {
    s.checkout != Corrupted,
    not(s.checkoutSidecar),
    s.report != Absent implies s.report == Captured(s.checkout),
  }
}
