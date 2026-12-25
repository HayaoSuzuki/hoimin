module environment_sticky_test {
  import environment_sticky.* from "./environment_sticky"
  import environment_contention as C from "./environment_contention"

  run lastResetTest = init.then(9.reps(_ => betweenStep)).expect(splitRead and Safety)
    .then(7.reps(_ => betweenStep)).expect(bothLate and Safety)
    .then(15.reps(_ => betweenStep)).expect(settled and bothLate and saturated and Safety)
    .expect(C::job(1).reply == C::Retired and C::job(2).reply == C::Unavailable)
  run orderTest = init.then(31.reps(_ => splitStep))
    .expect(settled and late(0) == Set(0) and C::job(3).reply == C::Retired and Safety)
  run firstFailureTest = init.then(28.reps(_ => beforeStep))
    .expect(settled and afterLoss and C::workers.forall(w => C::s.slot.get(w) == C::Quarantined) and Safety)
  run unreadTest = init.then(11.reps(_ => unreadStep)).expect(C::unread and Safety)
    .then(20.reps(_ => unreadStep)).expect(settled and afterLoss and Safety)
  run overlapTest = init.then(16.reps(_ => overlapStep)).expect(C::overlap and bothFailed and Safety)
    .then(16.reps(_ => overlapStep)).expect(settled and later(0).size() == 0 and Safety)
  run boundTest = init.then(35.reps(_ => longestStep))
    .expect(longest and settled and bothFailed and C::complete and Safety)
  run earlyTest = init.then(3.reps(_ => beforeStep)).then(load(0).fail())
  run skippedTest = init.then(3.reps(_ => betweenStep)).then(verdict(0).fail())
  run repeatedTest = init.then(5.reps(_ => unreadStep)).then(load(0).fail())
  run duplicateLossTest = init.then(beforeStep).then(lose(true).fail())
  run staleTest = init.then(7.reps(_ => staleStep)).expect(C::Safety and not(Safety))
}
