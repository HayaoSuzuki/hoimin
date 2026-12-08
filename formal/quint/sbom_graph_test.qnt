module SbomGraphTest {
  import SbomGraph.* from "./sbom_graph"

  action advanceOne = advance(false)
  action preflight = advanceOne.then(advanceOne).then(advanceOne)
  action walkFive = advanceOne.then(advanceOne).then(advanceOne).then(advanceOne).then(advanceOne)

  run reachableCycleConsumesItsPendingDuplicatesTest = init.then(begin(cycle)).then(preflight)
    .then(walkFive).then(advanceOne).then(advanceOne).then(advanceOne)
    .expect(s.result == Accepted and s.pops == edgeBudget(cycle) and Safety)

  run disconnectedCycleIsRejectedTest = init.then(begin(detachedCycle)).then(preflight)
    .then(walkFive).then(advanceOne).expect(s.result == Unreachable and Safety)

  run nestedComponentNeedsNoRowTest = init.then(begin(nestedOnly)).then(preflight)
    .then(walkFive).then(advanceOne).then(advanceOne)
    .expect(s.result == Accepted and not(s.seen.contains(4)) and Safety)

  run nestedRowIsOutsideGraphNodeSetTest = init.then(begin(nestedRow)).then(advanceOne).then(advanceOne)
    .expect(s.result == WrongNodes and Safety)

  run nestedReferenceCollisionIsRejectedBeforeDependenciesTest = init.then(begin(nestedCollision))
    .then(advanceOne).expect(s.result == DuplicateComponent and Safety)

  run duplicateEdgesAreRejectedBeforeTraversalTest = init.then(begin(duplicateEdge)).then(preflight)
    .expect(s.result == BadEdge and s.pops == 0 and Safety)

  run tableDuplicatesAreRejectedBeforeTraversalTest = init.then(begin(duplicateRow)).then(advanceOne).then(advanceOne)
    .expect(s.result == DuplicateRow and s.pops == 0 and Safety)
}
