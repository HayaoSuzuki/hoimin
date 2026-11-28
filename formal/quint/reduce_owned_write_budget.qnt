module ReduceOwnedWriteBudget {
  type Phase = Initial | Ready | Stopped
  type Budget = { phase: Phase, limit: int, owned: int, upper: int, attempts: int,
    scans: int, lastWrite: bool, exitCode: int, payload: int, reclaimed: int }

  var s: Budget

  action init = s' = { phase: Initial, limit: 100, owned: 0, upper: 0, attempts: 0,
    scans: 0, lastWrite: false, exitCode: 0, payload: 0, reclaimed: 0 }

  action sample(owned: int): bool = all {
    s.phase == Initial,
    owned < s.limit,
    s' = { ...s, phase: Ready, owned: owned, upper: owned },
  }

  action write(reclaimed: int, payload: int, measureOk: bool, bypass: bool): bool = {
    val afterReclaim = s.owned - reclaimed
    val needsScan = s.upper + payload >= s.limit
    val measured = not(needsScan) or measureOk
    val proposed = (if (needsScan) afterReclaim else s.upper) + payload
    val fits = measured and proposed < s.limit
    val admitted = fits or bypass
    all {
      s.phase == Ready,
      reclaimed <= s.owned,
      s' = { ...s, phase: if (admitted) Ready else Stopped,
        attempts: s.attempts + 1, scans: s.scans + (if (needsScan) 1 else 0),
        owned: afterReclaim + (if (admitted) payload else 0),
        upper: if (admitted) proposed else s.upper, lastWrite: admitted,
        exitCode: if (admitted) 0 else if (measured) 4 else 3,
        payload: payload, reclaimed: reclaimed },
    }
  }

  action scenario(initial: int, reclaimed: int, first: int, second: int, measureOk: bool, bypass: bool): bool =
    if (s.phase == Initial) sample(initial)
    else if (s.attempts == 0) write(reclaimed, first, measureOk, bypass)
    else write(0, second, measureOk, bypass)

  action fitsStep = scenario(54, 0, 18, 20, true, false)
  action reclaimedStep = scenario(90, 30, 20, 5, true, false)
  action exactStep = scenario(92, 4, 12, 0, true, false)
  action overStep = scenario(60, 0, 50, 0, true, false)
  action accumulatesStep = scenario(50, 0, 25, 25, true, false)
  action measurementFailedStep = scenario(90, 20, 20, 0, false, false)
  action unguardedStep = scenario(60, 0, 50, 0, true, true)

  action step = any { fitsStep, reclaimedStep, exactStep, overStep,
    accumulatesStep, measurementFailedStep }

  val Safety = all {
    s.owned < s.limit,
    s.owned <= s.upper,
    s.lastWrite implies (s.exitCode == 0 and s.upper < s.limit),
    s.phase == Stopped implies (not(s.lastWrite) and Set(3, 4).contains(s.exitCode)),
  }
}
