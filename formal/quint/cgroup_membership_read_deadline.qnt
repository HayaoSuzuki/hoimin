module CgroupMembershipReadDeadline {
  type ReadResult = MatchingPid | InvalidData | Interrupted | End | Failure
  type Decision = Pending | Present | Absent | Malformed | Unreadable | TimedOut
  type State = { started: bool, script: List[ReadResult], limit: int, attempts: int,
    found: bool, invalid: bool, decision: Decision }
  var s: State

  pure val splitRead = [MatchingPid, MatchingPid, End]
  pure val interruptedRead = [Interrupted, MatchingPid, End]
  pure val invalidRead = [MatchingPid, InvalidData, Failure]

  action init = s' = { started: false, script: [], limit: 0, attempts: 0,
    found: false, invalid: false, decision: Pending }

  action prepare(script: List[ReadResult], limit: int): bool = all {
    not(s.started),
    s' = { ...s, started: true, script: script, limit: limit },
  }

  action advance(legacy: bool): bool = all {
    s.started and s.decision == Pending and s.attempts < s.script.length(),
    s' = if (s.attempts >= s.limit and not(legacy)) { ...s, decision: TimedOut }
      else {
        val attempted = { ...s, attempts: s.attempts + 1 }
        match s.script.nth(s.attempts) {
          | MatchingPid => { ...attempted, found: true }
          | InvalidData => { ...attempted, invalid: true }
          | Interrupted => attempted
          | End => { ...attempted,
              decision: if (s.invalid) Malformed else if (s.found) Present else Absent }
          | Failure => { ...attempted, decision: Unreadable }
        }
      },
  }

  action scenario(script: List[ReadResult], limit: int, legacy: bool): bool =
    if (not(s.started)) prepare(script, limit)
    else if (s.decision != Pending) s' = s
    else advance(legacy)

  action beforeReadStep = scenario(splitRead, 0, false)
  action afterChunkStep = scenario(splitRead, 1, false)
  action afterInterruptStep = scenario(interruptedRead, 1, false)
  action beforeEofStep = scenario(interruptedRead, 2, false)
  action completeStep = scenario(interruptedRead, 3, false)
  action afterInvalidStep = scenario(invalidRead, 2, false)
  action readFailureStep = scenario(invalidRead, 3, false)
  action legacyStep = scenario(interruptedRead, 1, true)

  action step = any {
    all {
      nondet script = Set(splitRead, interruptedRead, invalidRead).oneOf()
      nondet limit = Set(0, 1, 2, 3).oneOf()
      prepare(script, limit),
    },
    advance(false),
  }

  val Safety = all {
    s.attempts <= s.limit,
    s.decision == TimedOut implies s.attempts == s.limit,
    s.decision == Present implies s.found and not(s.invalid) and
      s.script.nth(s.attempts - 1) == End,
  }
}
