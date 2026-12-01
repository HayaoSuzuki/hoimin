// Drives the shared report reader once the archive model reaches its verdict.
module ReportArchiveConnect {
  import ReportArchiveModel(ACCEPT_VALID_PREFIX = false) as A from "./report_archive"

  type Command = Init | Prepare({ index: int }) | Advance | ReadArchive
  var dispatch: Command
  var verdict: int

  action init = all { A::init, dispatch' = Init, verdict' = 0 }

  pure def fixture(index: int): A::Archive =
    if (index == 0) A::compressed
    else if (index == 1) A::plain
    else if (index == 2) A::twoFrames
    else if (index == 3) { ...A::compressed, end: A::TruncatedFrame }
    else if (index == 4) A::laterLargeWindow
    else if (index == 5) A::invalid
    else A::unusable

  action prepare(index: int): bool = all {
    A::openExisting(fixture(index)), dispatch' = Prepare({ index: index }), verdict' = verdict,
  }

  action advance = all {
    A::readStep(A::Progress), dispatch' = Advance, verdict' = verdict,
  }

  action observe = all {
    A::s.phase == A::Finished and verdict == 0,
    A::s' = A::s, dispatch' = ReadArchive,
    verdict' = if (A::s.result == A::ProgressRead(A::Usable)) 1
      else if (A::s.result == A::ProgressRead(A::Unusable)) 2 else 3,
  }

  action scenario(index: int): bool = any { prepare(index), advance, observe }

  action step = {
    nondet index = 0.to(6).oneOf()
    scenario(index)
  }

  action concatenatedStep = scenario(2)
  action corruptTailStep = scenario(3)
  action laterWindowStep = scenario(4)

  val Safety = A::Safety and (verdict != 0 implies A::s.phase == A::Finished)
}
