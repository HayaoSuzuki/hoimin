module ReleaseAncestryTest {
  import ReleaseAncestry.* from "./release_ancestry"

  run fullHistoryProvesAncestorTest = init.then(begin(2, 1)).then(fetch(true, Set()))
    .then(compare(true, true)).expect(s.phase == Eligible and Safety)

  run aShallowBoundaryCanHideAnAncestorOfAMergeTest = init
    .then(hiddenAncestorStep).then(hiddenAncestorStep).then(hiddenAncestorStep)
    .expect(s.phase == Incomplete and Safety)

  run unrelatedShallowBranchStillAllowsSkipTest = init
    .then(unrelatedCutStep).then(unrelatedCutStep).then(unrelatedCutStep)
    .expect(s.phase == Skipped and Safety)

  run visibleParentPathCertifiesAncestorEvenWithAnotherCutTest = init
    .then(begin(4, 1)).then(fetch(true, Set(3))).then(compare(true, true))
    .expect(s.phase == Eligible and Safety)

  run fetchFailureDoesNotReachComparisonTest = init.then(begin(2, 1)).then(fetch(false, Set()))
    .expect(s.phase == GitFailed and Safety)

  run comparisonErrorDoesNotSkipTest = init.then(begin(3, 1)).then(fetch(true, Set()))
    .then(compare(false, true)).expect(s.phase == GitFailed and Safety)

  run ignoringCutsCanSkipARealDescendantTest = init
    .then(assumesCompleteStep).then(assumesCompleteStep).then(assumesCompleteStep)
    .expect(s.phase == Skipped and not(Safety))
}
