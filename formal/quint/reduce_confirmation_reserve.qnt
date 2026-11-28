// One admission decision before starting or confirming a reduction candidate.
module ReduceConfirmationReserve {
  type ReserveCheck = { decided: bool, original: List[int], reduced: List[int],
    remaining: int, reserved: int, admitted: bool }

  var s: ReserveCheck

  action init = s' = { decided: false, original: [], reduced: [],
    remaining: 0, reserved: 0, admitted: false }

  pure def peak(samples: List[int]): int =
    samples.foldl(0, (previous, sample) => if (previous > sample) previous else sample)

  pure def reserve(original: List[int], reduced: List[int]): int = {
    val paired = 3 * (peak(original) + peak(reduced))
    paired + paired / 5
  }

  pure val maxNanosInU64 = 18446744073709551615
  pure val year = 31536000000000000
  pure val smallOriginal = [5, 2, 3]
  pure val smallReduced = [4, 6, 1]
  pure val wideOriginal = [100 * year, 90 * year, 99 * year]
  pure val wideReduced = [96 * year, 95 * year, 96 * year]

  action decide(original: List[int], reduced: List[int], remaining: int, narrow: bool): bool = {
    val full = reserve(original, reduced)
    val budget = if (narrow and full > maxNanosInU64) maxNanosInU64 else full
    all {
      not(s.decided),
      s' = { decided: true, original: original, reduced: reduced, remaining: remaining,
        reserved: budget, admitted: remaining > budget },
    }
  }

  action belowStep = decide(smallOriginal, smallReduced, 38, false)
  action equalStep = decide(smallOriginal, smallReduced, 39, false)
  action aboveStep = decide(smallOriginal, smallReduced, 40, false)
  action wideStep = decide(wideOriginal, wideReduced, 700 * year, false)
  action narrowedStep = decide(wideOriginal, wideReduced, 700 * year, true)

  action step = any { belowStep, equalStep, aboveStep, wideStep }

  val Safety = not(s.decided) or all {
    s.reserved == reserve(s.original, s.reduced),
    s.admitted == (s.remaining > reserve(s.original, s.reduced)),
  }
}
