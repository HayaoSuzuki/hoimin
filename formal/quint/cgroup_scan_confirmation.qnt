module CgroupScanConfirmation {
  type Phase = New | Scan | Confirm | Done
  type Evidence = Expired | Empty | Populated | Unreadable
  type Outcome = Pending | Continue | Settled | ScanFailed | BothFailed
  type State = { phase: Phase, scanFailed: bool, evidence: Evidence,
    inspected: bool, outcome: Outcome }
  var s: State

  action init = s' = { phase: New, scanFailed: false, evidence: Expired,
    inspected: false, outcome: Pending }

  action start(scanFailed: bool, evidence: Evidence): bool = all {
    s.phase == New,
    s' = { ...s, phase: Scan, scanFailed: scanFailed, evidence: evidence },
  }

  action finishScan(legacy: bool): bool = all {
    s.phase == Scan,
    s' = if (not(s.scanFailed)) { ...s, phase: Done, outcome: Continue }
      else if (legacy) { ...s, phase: Done, outcome: ScanFailed }
      else { ...s, phase: Confirm },
  }

  action confirm = all {
    s.phase == Confirm,
    s' = { ...s, phase: Done, inspected: s.evidence != Expired,
      outcome: match s.evidence {
        | Empty => Settled
        | Populated => ScanFailed
        | Expired => ScanFailed
        | Unreadable => BothFailed
      } },
  }

  action scenario(scanFailed: bool, evidence: Evidence, legacy: bool): bool = match s.phase {
    | New => start(scanFailed, evidence)
    | Scan => finishScan(legacy)
    | Confirm => confirm
    | Done => s' = s
  }

  action emptyStep = scenario(true, Empty, false)
  action populatedStep = scenario(true, Populated, false)
  action unknownStep = scenario(true, Unreadable, false)
  action expiredStep = scenario(true, Expired, false)
  action cleanStep = scenario(false, Empty, false)
  action legacyStep = scenario(true, Empty, true)

  action step = any {
    all {
      nondet failed = Bool.oneOf()
      nondet evidence = Set(Expired, Empty, Populated, Unreadable).oneOf()
      start(failed, evidence),
    },
    finishScan(false), confirm,
  }

  val Safety = all {
    s.inspected implies (s.scanFailed and s.evidence != Expired),
    (s.phase == Done and s.scanFailed and s.evidence != Expired) implies s.inspected,
    (s.phase == Done and s.scanFailed and s.evidence == Empty) implies s.outcome == Settled,
    s.outcome == Settled implies (s.inspected and s.evidence == Empty),
    s.outcome == BothFailed implies (s.inspected and s.evidence == Unreadable),
    s.outcome == ScanFailed implies s.evidence.in(Set(Populated, Expired)),
  }
}
