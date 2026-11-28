module ReduceTrialCertification {
  type Trial = { decided: bool, completed: int, deadline: int, validEvidence: bool,
    earlierBest: bool, certified: bool, stopped: bool, best: int }

  var s: Trial

  action init = s' = { decided: false, completed: 0, deadline: 0, validEvidence: false,
    earlierBest: false, certified: false, stopped: false, best: 0 }

  // Candidate 2 has faster measurements than the earlier candidate when one exists.
  action record(completed: int, validEvidence: bool, earlierBest: bool, ignoreDeadline: bool): bool = {
    val deadline = 100
    val onTime = completed < deadline
    val accepted = validEvidence and onTime
    all {
      not(s.decided),
      s' = { decided: true, completed: completed, deadline: deadline, validEvidence: validEvidence,
        earlierBest: earlierBest, certified: if (ignoreDeadline) validEvidence else accepted,
        stopped: not(onTime), best: if (accepted) 2 else if (earlierBest) 1 else 0 },
    }
  }

  action beforeStep = record(99, true, false, false)
  action equalStep = record(100, true, true, false)
  action afterStep = record(101, true, false, false)
  action rejectedStep = record(99, false, true, false)
  action falseCertificationStep = record(100, true, true, true)

  action step = {
    nondet completed = Set(99, 100, 101).oneOf()
    nondet validEvidence = Set(false, true).oneOf()
    nondet earlierBest = Set(false, true).oneOf()
    record(completed, validEvidence, earlierBest, false)
  }

  val Safety = not(s.decided) or all {
    s.certified == (s.best == 2),
    s.certified implies (s.completed < s.deadline and s.validEvidence),
    s.stopped == (s.completed >= s.deadline),
    (s.earlierBest and not(s.certified)) implies s.best == 1,
  }
}
