// Ancestry as observed after fetching. A cut has the object of the commit
// but hides all its parent links from Git's traversal.
module ReleaseAncestry {
  type Phase = Idle | Fetching | Comparing | Eligible | Skipped | Incomplete | GitFailed
  type State = { phase: Phase, candidate: int, released: int, cuts: Set[int] }
  var s: State

  pure val parents = Map(0 -> Set(), 1 -> Set(0), 2 -> Set(1), 3 -> Set(0), 4 -> Set(2, 3))
  pure val commits = 0.to(4)
  pure val allCuts = 1.to(4).fold(Set(Set()), (sets, cut) =>
    sets.union(sets.map(cuts => cuts.union(Set(cut)))))

  pure def reachable(start: int, cuts: Set[int]): Set[int] = commits.fold(Set(start), (seen, _) =>
    seen.exclude(cuts).fold(seen, (more, commit) => more.union(parents.get(commit))))

  action init = s' = { phase: Idle, candidate: 0, released: 0, cuts: Set() }

  action begin(candidate: int, released: int): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Fetching, candidate: candidate, released: released },
  }

  action fetch(ok: bool, cuts: Set[int]): bool = all {
    s.phase == Fetching,
    s' = if (ok) { ...s, phase: Comparing, cuts: cuts } else { ...s, phase: GitFailed },
  }

  action compare(ok: bool, checkBoundary: bool): bool = {
    val known = reachable(s.candidate, s.cuts)
    val phase = if (not(ok)) GitFailed
      else if (known.contains(s.released)) Eligible
      else if (checkBoundary and known.intersect(s.cuts) != Set()) Incomplete
      else Skipped
    all { s.phase == Comparing, s' = { ...s, phase: phase } }
  }

  action step = any {
    {
      nondet candidate = commits.oneOf()
      nondet released = commits.oneOf()
      begin(candidate, released)
    },
    {
      nondet cuts = allCuts.oneOf()
      fetch(true, cuts)
    },
    fetch(false, Set()),
    compare(true, true),
    compare(false, true),
  }

  action hiddenAncestor(checkBoundary: bool): bool = match s.phase {
    | Idle => begin(4, 1)
    | Fetching => fetch(true, Set(2))
    | Comparing => compare(true, checkBoundary)
    | _ => s' = s
  }

  action hiddenAncestorStep = hiddenAncestor(true)
  action assumesCompleteStep = hiddenAncestor(false)

  action unrelatedCutStep = match s.phase {
    | Idle => begin(3, 1)
    | Fetching => fetch(true, Set(2))
    | Comparing => compare(true, true)
    | _ => s' = s
  }

  val Safety = {
    val full = reachable(s.candidate, Set())
    val known = reachable(s.candidate, s.cuts)
    all {
      (s.phase == Eligible) implies (full.contains(s.released) and known.contains(s.released)),
      (s.phase == Skipped) implies (not(full.contains(s.released)) and known.intersect(s.cuts) == Set()),
      (s.phase == Incomplete) implies (not(known.contains(s.released)) and known.intersect(s.cuts) != Set()),
    }
  }
}
