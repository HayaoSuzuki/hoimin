module PyPIDirectoryPublicationTest {
  import PyPIDirectoryPublication.* from "./pypi_directory_publication"

  run interruptedCopyCanRetryTest =
    init.then(start(A)).then(transfer(A, Copying, Partial)).then(interrupt(A))
      .expect(and { s.output == Missing, canStart(A) })
      .then(start(A)).then(transfer(A, Copying, Partial)).then(transfer(A, Partial, Copied))
      .then(review(A, true)).then(publish(A, false)).then(interrupt(A))
      .expect(and { s.output == Verified(A), not(canStart(A)) })

  run onlyOneConcurrentPublicationSucceedsTest =
    init.then(start(A)).then(start(B))
      .then(transfer(A, Copying, Partial)).then(transfer(B, Copying, Partial))
      .then(transfer(A, Partial, Copied)).then(transfer(B, Partial, Copied))
      .then(review(A, true)).then(review(B, true)).then(publish(A, false)).then(publish(B, false))
      .expect(s.output == Verified(A))

  run occupiedDirectoryIsPreservedTest =
    init.then(start(A)).then(transfer(A, Copying, Partial)).then(transfer(A, Partial, Copied))
      .then(review(A, true)).then(occupy).then(publish(A, false))
      .expect(s.output == Foreign)

  run rejectsChangedCopyTest =
    init.then(start(A)).then(transfer(A, Copying, Partial)).then(transfer(A, Partial, Copied))
      .then(review(A, false)).expect(and { s.phases.get(A) == Done, s.output == Missing })
}
