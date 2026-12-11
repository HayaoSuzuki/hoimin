module SbomCheckoutLeaseTest {
  import SbomCheckoutLease.* from "./sbom_checkout_lease"

  run captureAndVersionChangeWaitForSidecarCleanupTest =
    init.then(start(First)).then(generate(First))
      .expect(not(free) and s.sidecar == Produced(First))
      .then(finish(First)).then(stamp(false)).then(start(Second)).then(generate(Second))
      .expect(s.holder == Capturing({ who: Second, snapshot: 1, generated: true }) and Safety)
      .then(finish(Second)).expect(free and Safety)

  run precleanWithoutLeaseRemovesSidecarTest =
    init.then(start(First)).then(generate(First)).then(precleanWithoutLease)
      .expect(not(Safety))

  run stampWithoutLeaseChangesCapturedVersionTest =
    init.then(start(First)).then(generate(First)).then(stamp(true)).expect(not(Safety))
}
