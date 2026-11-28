module ReduceDiskSampleDeadline {
  type Reply = Pending | CapacityOk | CapacityDenied
  type Outcome = Waiting | Admitted | DiskStopped | Expired | Cancelled
  type Sample = { now: int, deadline: int, reply: Reply, interrupted: bool, outcome: Outcome }

  var s: Sample

  action init = s' = { now: 0, deadline: 10, reply: Pending, interrupted: false, outcome: Waiting }

  action observe(now: int, reply: Reply, interrupted: bool, waitAfterDeadline: bool): bool = all {
    s.outcome == Waiting and now > s.now,
    s' = { ...s, now: now, reply: reply, interrupted: interrupted,
      outcome: if (now >= s.deadline and not(waitAfterDeadline)) Expired
        else if (interrupted) Cancelled
        else match reply {
          | Pending => Waiting
          | CapacityOk => Admitted
          | CapacityDenied => DiskStopped
        },
    },
  }

  action heldStep = observe(s.deadline, Pending, false, false)
  action tiedStep = observe(s.deadline, CapacityOk, false, false)
  action availableStep = observe(s.deadline - 1, CapacityOk, false, false)
  action rejectedStep = observe(s.deadline - 1, CapacityDenied, false, false)
  action interruptHeldStep = observe(s.deadline - 1, Pending, true, false)
  action interruptReplyStep = observe(s.deadline - 1, CapacityOk, true, false)
  action interruptDeadlineStep = observe(s.deadline, CapacityOk, true, false)
  action stallStep = observe(s.deadline, Pending, false, true)

  action step = any { heldStep, tiedStep, availableStep, rejectedStep,
    interruptHeldStep, interruptReplyStep, interruptDeadlineStep }

  val Safety = all {
    (s.outcome == Expired) == (s.now >= s.deadline),
    (s.outcome == Cancelled) == (s.now < s.deadline and s.interrupted),
    (s.outcome == Admitted) implies (s.reply == CapacityOk),
    (s.outcome == Waiting) implies (s.reply == Pending),
  }
}
