module ReduceDiskSampleDeadline {
  type Reply = Pending | CapacityOk | CapacityDenied
  type Outcome = Waiting | Admitted | DiskStopped | Expired
  type Sample = { now: int, deadline: int, reply: Reply, outcome: Outcome }

  var s: Sample

  action init = s' = { now: 0, deadline: 10, reply: Pending, outcome: Waiting }

  action observe(now: int, reply: Reply, waitAfterDeadline: bool): bool = all {
    s.outcome == Waiting and now > s.now,
    s' = { ...s, now: now, reply: reply,
      outcome: if (now >= s.deadline and not(waitAfterDeadline)) Expired
        else match reply {
          | Pending => Waiting
          | CapacityOk => Admitted
          | CapacityDenied => DiskStopped
        },
    },
  }

  action heldStep = observe(s.deadline, Pending, false)
  action tiedStep = observe(s.deadline, CapacityOk, false)
  action availableStep = observe(s.deadline - 1, CapacityOk, false)
  action rejectedStep = observe(s.deadline - 1, CapacityDenied, false)
  action stallStep = observe(s.deadline, Pending, true)

  action step = any { heldStep, tiedStep, availableStep, rejectedStep }

  val Safety = all {
    (s.outcome == Expired) == (s.now >= s.deadline),
    (s.outcome == Admitted) implies (s.reply == CapacityOk),
    (s.outcome == Waiting) implies (s.reply == Pending),
  }
}
