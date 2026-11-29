module CgroupProbeCleanupSpec {
  const RETAIN_UNWAITABLE: bool
  type Poll = Running | Reaped | Unwaitable | RetryableError
  type Target = Descriptor | Number | NoSignal
  type Evidence = { poll: Poll, descriptor: bool, reapSettled: bool,
    firstPathsClean: bool, finalPathsClean: bool }
  type State = { attempted: bool, wasRetained: bool, childRetained: bool, complete: bool,
    evidence: Evidence, signal: Target }
  var s: State

  pure val settled = { poll: Unwaitable, descriptor: true, reapSettled: false,
    firstPathsClean: true, finalPathsClean: true }

  action init = s' = { attempted: false, wasRetained: true, childRetained: true,
    complete: false, evidence: settled, signal: NoSignal }

  action cleanProbe(evidence: Evidence): bool = all {
    not(s.complete),
    val kept = match evidence.poll {
      | Running => not(evidence.reapSettled)
      | Reaped => false
      | Unwaitable => RETAIN_UNWAITABLE
      | RetryableError => true
    }
    val retained = s.childRetained and kept
    val target = if (s.childRetained and evidence.poll == Running)
      (if (evidence.descriptor) Descriptor else Number) else NoSignal
    s' = { attempted: true, wasRetained: s.childRetained, childRetained: retained,
      complete: not(retained) and evidence.finalPathsClean, evidence: evidence, signal: target },
  }

  action unwaitableStep = cleanProbe(settled)
  action recoverPathsStep = cleanProbe({ ...settled, firstPathsClean: false, finalPathsClean: s.attempted })
  action runningDescriptorStep = cleanProbe({ ...settled, poll: Running, reapSettled: true })
  action step = all {
    nondet poll = Set(Running, Reaped, Unwaitable, RetryableError).oneOf()
    nondet descriptor = Bool.oneOf()
    nondet reapSettled = Bool.oneOf()
    nondet firstPathsClean = Bool.oneOf()
    nondet finalPathsClean = Bool.oneOf()
    cleanProbe({ poll: poll, descriptor: descriptor, reapSettled: reapSettled,
      firstPathsClean: firstPathsClean, finalPathsClean: finalPathsClean }),
  }

  val Safety = not(s.attempted) or all {
    s.evidence.poll == Unwaitable implies (not(s.childRetained) and s.signal == NoSignal),
    not(s.wasRetained) implies (not(s.childRetained) and s.signal == NoSignal),
    s.signal != NoSignal implies (s.wasRetained and s.evidence.poll == Running),
    (s.signal != NoSignal and s.evidence.descriptor) implies s.signal == Descriptor,
    s.complete == (not(s.childRetained) and s.evidence.finalPathsClean),
  }
}

module CgroupProbeCleanup { import CgroupProbeCleanupSpec(RETAIN_UNWAITABLE=false).* }
module CgroupProbeCleanupRetainsLostChild { import CgroupProbeCleanupSpec(RETAIN_UNWAITABLE=true).* }
