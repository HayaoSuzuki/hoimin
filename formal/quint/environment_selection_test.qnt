module environment_selection_test {
  import environment_selection.* from "./environment_selection"
  run plainTest = init.then(plan(Plain)).then(edit(Project)).then(verify(files))
    .expect(plain and Safety)
  run unknownTest = init.then(plan(Missing)).expect(unknown and Safety)
  run projectTest = init.then(plan(Integration)).then(edit(Project)).then(verify(files))
    .expect(stale and Safety)
  run hookTest = init.then(plan(Functional)).then(edit(Hook)).then(verify(files))
    .expect(stale and Safety)
  run seedTest = init.then(plan(Functional)).then(edit(Seed)).then(verify(files))
    .expect(stale and Safety)
  run omitTest = init.then(omitSeedStep).then(omitSeedStep).then(omitSeedStep)
    .expect(not(Safety))
  run cleanupTest = init.then(plan(Functional)).then(verify(files)).then(seal)
    .then(reap).expect(pending and Safety).then(drain).then(dispose).expect(released and Safety)
  run reverseTest = init.then(plan(Integration)).then(verify(files)).then(seal)
    .then(drain).expect(pending and Safety).then(reap).then(dispose).expect(released and Safety)
}
