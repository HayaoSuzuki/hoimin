module ReduceArtifactCapacity {
  type Capacity = { decided: bool, owned: int, free: List[int], additional: int,
    limit: int, reserve: int, fits: bool }

  var s: Capacity

  action init = s' = { decided: false, owned: 0, free: [], additional: 0,
    limit: 0, reserve: 0, fits: false }

  pure val maxU64 = 18446744073709551615

  pure def strict(owned: int, free: List[int], additional: int, limit: int, reserve: int): bool =
    owned + additional < limit and free.length() > 0 and
      free.foldl(true, (fits, available) => fits and reserve + additional < available)

  action check(owned: int, free: List[int], additional: int, limit: int, reserve: int,
      inclusive: bool): bool = all {
    not(s.decided),
    s' = { decided: true, owned: owned, free: free, additional: additional, limit: limit,
      reserve: reserve, fits: if (inclusive)
        owned + additional <= limit and free.length() > 0 and
          free.foldl(true, (fits, available) => fits and reserve + additional <= available)
        else strict(owned, free, additional, limit, reserve) },
  }

  action headroomStep = check(189, [300, 111], 10, 200, 100, false)
  action exactOwnedStep = check(190, [300, 111], 10, 200, 100, false)
  action exactReserveStep = check(189, [300, 110], 10, 200, 100, false)
  action ownedOverflowStep = check(maxU64, [300], 1, maxU64, 100, false)
  action reserveOverflowStep = check(0, [maxU64], 10, 200, maxU64 - 2, false)
  action missingStep = check(189, [], 10, 200, 100, false)
  action inclusiveStep = check(190, [300, 111], 10, 200, 100, true)

  action step = any { headroomStep, exactOwnedStep, exactReserveStep,
    ownedOverflowStep, reserveOverflowStep, missingStep }

  val Safety = not(s.decided) or s.fits == strict(s.owned, s.free, s.additional, s.limit, s.reserve)
}
