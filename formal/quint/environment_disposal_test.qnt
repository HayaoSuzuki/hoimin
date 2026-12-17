module environment_disposal_test {
  import environment_disposal.* from "./environment_disposal"
  action start = begin.then(drain).then(reap).then(register(false))
  run noProofTest = init.then(begin).then(drain).then(register(true)).expect(not(Safety))
  run noOutputTest = init.then(begin).then(reap).then(register(true)).expect(not(Safety))
  run retryTest = init.then(start).then(cutoff(0)).then(launch(1)).then(finish(1, Removed))
    .then(observe(false)).then(begin).then(register(false)).expect(retry and Safety)
    .then(launch(0)).then(finish(0, Failed)).then(observe(false)).expect(mixed and Safety)
  run cancellationTest = init.then(start).then(launch(0)).then(leave).expect(lostWaiter and Safety)
    .then(finish(0, Unknown)).then(cutoff(1)).then(begin).then(observe(false))
    .then(begin).then(register(false)).then(launch(1)).then(finish(1, Removed))
    .then(observe(false)).expect(mixed and retained and Safety)
  run forgetTest = init.then(start).then(launch(0)).then(finish(0, Failed))
    .then(cutoff(1)).then(observe(true)).expect(not(Safety))
}
