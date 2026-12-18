// A plan binds the selector and the project, hook and seed digests.
// A single lease represents one ID in the managed_environment model.
module environment_selection {
  type Name = Plain | Database | Queue | Missing
  type Phase = Planning | Planned | Rejected | Active | Closing | Closed
  type File = Project | Hook | Seed
  val files = Set(Project, Hook, Seed)
  var s: {phase: Phase, name: Name, changed: Set[File], reads: bool, conflict: bool,
          launches: int, reaped: bool, output: bool, destroyed: int}
  action init = s' = {phase: Planning, name: Plain, changed: Set(), reads: false, conflict: false,
    launches: 0, reaped: false, output: false, destroyed: 0}
  // Each read concerns one normalized path in a named environment.
  pure def consistent(first: int, later: List[int]): bool =
    later.foldl(true, (ok, digest) => ok and digest == first)
  action planWithReads(n: Name, first: int, later: List[int]): bool = all {
    s.phase == Planning,
    s' = s.with("name", n).with("reads", n != Plain)
      .with("conflict", n != Plain and later.indices().exists(i => later[i] != first))
      .with("phase", if (n == Missing or (n != Plain and not(consistent(first, later))))
        Rejected else Planned)
  }
  action plan(n: Name): bool = planWithReads(n, 0, [])
  action edit(f: File): bool = all {
    s.phase == Planned, s' = s.with("changed", s.changed.union(Set(f)))
  }
  action verify(tracked: Set[File]): bool = all {
    s.phase == Planned,
    val ok = s.name == Plain or s.changed.intersect(tracked) == Set()
    s' = s.with("phase", if (ok) Active else Rejected)
      .with("launches", if (ok and s.name != Plain) 1 else 0)
  }
  action seal = all {s.phase == Active, s' = s.with("phase", Closing)}
  action reap = all {s.phase == Closing, s' = s.with("reaped", true)}
  action drain = all {s.phase == Closing, s' = s.with("output", true)}
  action dispose = all {
    s.phase == Closing, s.reaped, s.output,
    s' = s.with("phase", Closed).with("destroyed", s.destroyed + s.launches)
  }
  val plain = s.name == Plain and s.phase == Active
  val stale = s.phase == Rejected and s.name != Missing
  val unknown = s.name == Missing
  val pending = s.phase == Closing and s.reaped != s.output and s.launches == 1
  val released = s.destroyed == 1
  val Safety = all {
    s.reads iff s.name != Plain,
    unknown implies s.phase == Rejected,
    s.conflict implies s.phase == Rejected,
    s.phase == Rejected implies s.launches == 0,
    s.name == Plain implies (s.launches == 0 and not(stale)),
    s.launches > 0 implies (s.changed == Set() and s.name != Plain),
    s.destroyed <= s.launches and s.launches <= 1,
    released implies (s.phase == Closed and s.reaped and s.output),
    s.phase == Closed implies s.launches == s.destroyed
  }
  action omitSeedStep =
    if (s.phase == Planning) plan(Database)
    else if (s.changed == Set()) edit(Seed)
    else verify(Set(Project, Hook))
  action step = any {
    plan(Plain), plan(Database), plan(Queue), plan(Missing), planWithReads(Database, 0, [1,0]),
    edit(Project), edit(Seed), edit(Hook), verify(files), verify(files),
    seal, reap, drain, dispose
  }
}
