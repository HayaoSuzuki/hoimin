module ReduceDiskSampleDeadlineSpec {
  const IGNORE_PUBLISHED_STOP: bool
  type Reply = Pending | CapacityOk | CapacityDenied
  type Outcome = Waiting | Admitted | DiskStopped | Expired | Cancelled
  type Sample = { now: int, deadline: int, reply: Reply, interrupted: bool, publishedStop: bool, outcome: Outcome }

  var s: Sample

  action init = s' = { now: 0, deadline: 10, reply: Pending, interrupted: false, publishedStop: false, outcome: Waiting }

  action observe(now: int, reply: Reply, interrupted: bool, publishedStop: bool, waitAfterDeadline: bool): bool = all {
    s.outcome == Waiting and now > s.now,
    s' = { ...s, now: now, reply: reply, interrupted: interrupted, publishedStop: publishedStop,
      outcome: if (now >= s.deadline and not(waitAfterDeadline)) Expired
        else if (interrupted) Cancelled
        else if (publishedStop and not(IGNORE_PUBLISHED_STOP)) DiskStopped
        else match reply {
          | Pending => Waiting
          | CapacityOk => Admitted
          | CapacityDenied => DiskStopped
        },
    },
  }

  action heldStep = observe(s.deadline, Pending, false, false, false)
  action tiedStep = observe(s.deadline, CapacityOk, false, false, false)
  action availableStep = observe(s.deadline - 1, CapacityOk, false, false, false)
  action rejectedStep = observe(s.deadline - 1, CapacityDenied, false, false, false)
  action interruptHeldStep = observe(s.deadline - 1, Pending, true, false, false)
  action interruptReplyStep = observe(s.deadline - 1, CapacityOk, true, false, false)
  action interruptDeadlineStep = observe(s.deadline, CapacityOk, true, false, false)
  action publishedStopStep = observe(s.deadline - 1, Pending, false, true, false)
  action publishedInterruptStep = observe(s.deadline - 1, Pending, true, true, false)
  action publishedDeadlineStep = observe(s.deadline, Pending, false, true, false)
  action stallStep = observe(s.deadline, Pending, false, false, true)

  action step = any { heldStep, tiedStep, availableStep, rejectedStep,
    interruptHeldStep, interruptReplyStep, interruptDeadlineStep,
    publishedStopStep, publishedInterruptStep, publishedDeadlineStep }

  val Safety = all {
    (s.outcome == Expired) == (s.now >= s.deadline),
    (s.outcome == Cancelled) == (s.now < s.deadline and s.interrupted),
    (s.outcome == Admitted) implies (s.reply == CapacityOk),
    (s.outcome == Waiting) implies (s.reply == Pending),
    (s.publishedStop and s.now < s.deadline and not(s.interrupted)) implies s.outcome == DiskStopped,
  }
}

module ReduceDiskSampleDeadline { import ReduceDiskSampleDeadlineSpec(IGNORE_PUBLISHED_STOP=false).* }
module ReduceDiskSampleIgnoresPublishedStop { import ReduceDiskSampleDeadlineSpec(IGNORE_PUBLISHED_STOP=true).* }
