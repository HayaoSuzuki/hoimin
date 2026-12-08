// Post-upload verification may retry an index 404. Inspection treats only
// absence of the release metadata as permission to upload.
module PyPIPropagation {
  type Mode = Inspect | Verify
  type Phase = Unstarted | Admitted | Checking | Sleeping | Finished
  type Reply = NoReply | Valid | MetadataMissing | ResourceMissing | OtherHttp | Invalid
  type Result = Pending | Absent | Verified | Failed
  type State = { mode: Mode, phase: Phase, time: int, admittedAt: int, attempts: int,
    backoff: int, wakeAfter: int, lastReply: Reply, result: Result }

  var s: State

  // Reduced ticks and attempts for interleavings around both bounds.
  pure val deadline = 6
  pure val maxAttempts = 4
  pure val maxBackoff = 2

  pure def smaller(a: int, b: int): int = if (a < b) a else b
  pure def missing(reply: Reply): bool = reply.in(Set(MetadataMissing, ResourceMissing))

  action init = s' = { mode: Verify, phase: Unstarted, time: 0, admittedAt: 0, attempts: 0,
    backoff: 1, wakeAfter: 0, lastReply: NoReply, result: Pending }

  action begin(mode: Mode): bool = all {
    s.phase == Unstarted,
    s' = { ...s, mode: mode, phase: Admitted, attempts: 1 },
  }

  action start(time: int): bool = all {
    s.phase == Admitted and time >= s.time,
    s' = { ...s, phase: Checking, time: time },
  }

  action completeWithPolicy(reply: Reply, time: int, acceptSubresource404: bool): bool = all {
    s.phase == Checking and time >= s.time and reply != NoReply,
    val observed = { ...s, time: time, lastReply: reply }
    val absent = s.mode == Inspect and
      (reply == MetadataMissing or (acceptSubresource404 and reply == ResourceMissing))
    val retry = s.mode == Verify and missing(reply) and s.attempts < maxAttempts and time < deadline
    s' = if (retry) { ...observed, phase: Sleeping, wakeAfter: time + smaller(s.backoff, deadline - time) }
      else { ...observed, phase: Finished,
        result: if (absent) Absent else if (reply == Valid) Verified else Failed },
  }

  action complete(reply: Reply, time: int): bool = completeWithPolicy(reply, time, false)

  action wake(time: int): bool = all {
    s.phase == Sleeping and time >= s.wakeAfter,
    s' = if (time < deadline)
      { ...s, phase: Admitted, time: time, admittedAt: time,
        backoff: smaller(s.backoff * 2, maxBackoff), attempts: s.attempts + 1 }
      else { ...s, phase: Finished, time: time, result: Failed },
  }

  action step = {
    nondet mode = Set(Inspect, Verify).oneOf()
    nondet elapsed = Set(0, 1, 3, 6).oneOf()
    nondet reply = Set(Valid, MetadataMissing, ResourceMissing, OtherHttp, Invalid).oneOf()
    any { begin(mode), start(s.time + elapsed), complete(reply, s.time + elapsed),
      wake(s.wakeAfter + elapsed) }
  }

  action exactDeadlineStep =
    if (s.phase == Unstarted) begin(Verify)
    else if (s.phase == Admitted) start(s.time)
    else if (s.phase == Checking) complete(MetadataMissing, deadline - 1)
    else wake(deadline)

  action lateSuccessStep =
    if (s.phase == Unstarted) begin(Verify)
    else if (s.phase == Admitted) start(s.time)
    else complete(Valid, deadline + 1)

  action lateStartStep =
    if (s.phase == Unstarted) begin(Verify)
    else if (s.phase == Sleeping) wake(s.wakeAfter)
    else if (s.phase == Admitted) start(if (s.attempts == 1) s.time else deadline + 1)
    else if (s.attempts == 1) complete(MetadataMissing, s.time)
    else complete(Valid, s.time)

  action subresourceMissingStep =
    if (s.phase == Unstarted) begin(Verify)
    else if (s.phase == Admitted) start(s.time)
    else if (s.phase == Sleeping) wake(s.wakeAfter)
    else if (s.attempts == 1) complete(ResourceMissing, 0)
    else complete(Valid, s.time + 1)

  action inspectSubresource404Step =
    if (s.phase == Unstarted) begin(Inspect)
    else if (s.phase == Admitted) start(s.time)
    else complete(ResourceMissing, 0)

  action treatsSubresourceAsAbsentStep =
    if (s.phase == Unstarted) begin(Inspect)
    else if (s.phase == Admitted) start(s.time)
    else completeWithPolicy(ResourceMissing, 0, true)

  val Safety = all {
    s.attempts <= maxAttempts,
    s.admittedAt <= s.time,
    (s.phase != Unstarted) implies (s.attempts >= 1 and s.admittedAt < deadline),
    (s.phase == Finished) iff (s.result != Pending),
    (s.phase == Sleeping) implies all {
      s.mode == Verify, s.attempts < maxAttempts, missing(s.lastReply),
      s.time < s.wakeAfter and s.wakeAfter <= deadline,
    },
    (s.result == Absent) implies (s.mode == Inspect and s.lastReply == MetadataMissing and s.attempts == 1),
    (s.result == Verified) implies s.lastReply == Valid,
  }
}
