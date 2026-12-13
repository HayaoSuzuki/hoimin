module ReleaseAssemblyInputTest {
  import ReleaseAssemblyInput.* from "./release_assembly_input"

  run sameFileStillCopiedAfterPathMovesTest =
    init.then(inspect).then(openInput(true, true)).then(replace(Regular(1)))
      .then(copyInput).expect(s.copied == Regular(0) and Safety)

  run replacementRejectedBeforeCopyTest =
    init.then(inspect).then(replace(Regular(1))).then(openInput(true, true))
      .expect(s.phase == Finished and s.copied == Missing and Safety)

  run fifoRefusedWithoutWaitingTest =
    init.then(inspect).then(replace(Fifo)).then(openInput(true, true))
      .expect(s.phase == Finished and s.copied == Missing and Safety)

  run acceptingReplacementViolatesSafetyTest =
    init.then(inspect).then(replace(Regular(1))).then(openInput(false, true))
      .then(copyInput).expect(s.copied == Regular(1) and not(Safety))

  run waitingForFifoViolatesSafetyTest =
    init.then(inspect).then(replace(Fifo)).then(openInput(true, false))
      .expect(s.phase == Waiting and not(Safety))
}
