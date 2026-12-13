module ReleaseDirectoryLeaseTest {
  import ReleaseDirectoryLease.* from "./release_directory_lease"

  run differentTemporaryDirectoriesShareInventoryTest =
    init.then(open(A, Inventory)).then(open(B, Inventory)).then(enter(A, Physical))
      .expect(all {
        not(mayEnter({ key: Inventory, generation: 0 }, Physical)),
        mayEnter({ key: Inventory, generation: 0 }, SplitTemporary),
      })
      .then(finish(A, false)).then(enter(B, Physical)).expect(Safety)

  run independentSbomStagesOverlapTest =
    init.then(open(A, Primary)).then(open(B, Secondary))
      .then(enter(A, Physical)).then(enter(B, Physical)).expect(Safety)

  run staleDirectoryDescriptorCannotEnterRecreatedStageTest =
    init.then(open(A, Primary)).then(enter(A, Physical)).then(open(B, Primary))
      .then(finish(A, true))
      .expect(all {
        not(mayEnter({ key: Primary, generation: 0 }, Physical)),
        mayEnter({ key: Primary, generation: 0 }, UncheckedGeneration),
      })
      .then(retry(B)).then(open(B, Primary)).then(enter(B, Physical)).expect(Safety)
}
