// One managed handle, from selection through submission for disposal.
// Plain has no explicit fingerprint inputs. All three files are copied
// for every selector. A change toggles two byte versions.
module environment_selection {
  type Name = Plain | Database | Queue | Missing
  type Phase = Planning | Planned | Verified | Loaded | Copied | Validated | Published | Admitted
    | Rejected | Active | Closing | Closed
  type File = Project | Hook | Seed
  type Changes = { project: bool, hook: bool, seed: bool }
  pure val clean = { project: false, hook: false, seed: false }
  type Selection = {phase: Phase, name: Name, changed: Changes, verified: Changes, copied: Changes, live: Changes, publication: Changes,
          projectAtReload: bool, reads: bool, conflict: bool,
          reserved: int, reaped: bool, output: bool, submitted: int}
  var s: Selection
  pure val initial: Selection = {phase: Planning, name: Plain, changed: clean, verified: clean,
    copied: clean, live: clean, publication: clean, projectAtReload: false, reads: false, conflict: false,
    reserved: 0, reaped: false, output: false, submitted: 0}
  action init = s' = initial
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
  action change(f: File): bool = all {
    Set(Planned, Verified, Loaded, Copied, Validated, Published).contains(s.phase),
    val c = s.changed
    s' = s.with("changed", match f {
      | Project => c.with("project", not(c.project))
      | Hook => c.with("hook", not(c.hook))
      | Seed => c.with("seed", not(c.seed))
    })
  }
  action verify(trackSeed: bool): bool = all {
    s.phase == Planned,
    val ok = s.name == Plain or not(s.changed.project or s.changed.hook or (trackSeed and s.changed.seed))
    s' = s.with("phase", if (ok) Verified else Rejected).with("verified", s.changed)
  }
  action reload = all {
    s.phase == Verified,
    s' = s.with("phase", if (s.name == Plain or not(s.changed.project)) Loaded else Rejected)
      .with("projectAtReload", s.changed.project)
  }
  action capture = all {
    s.phase == Loaded, s' = s.with("phase", Copied).with("copied", s.changed)
  }
  action preflight = all {
    s.phase == Copied,
    val ok = s.name == Plain or (s.changed == clean and s.copied == clean)
    s' = s.with("live", s.changed).with("phase", if (ok) Validated else Rejected)
  }
  // The pending snapshot can be published only after a fresh comparison.
  action publish = all {
    s.phase == Validated,
    s' = s.with("publication", s.changed)
      .with("phase", if (s.changed == s.copied) Published else Rejected)
  }
  // Worker creation precedes the baseline. Recheck all copied originals,
  // including files outside the selected environment's fingerprint.
  action originals = all {
    s.phase == Published,
    s' = s.with("phase", if (s.changed == s.copied) Admitted else Rejected)
  }
  action cancelCopy = all {
    s.phase == Published, s' = s.with("phase", Closing)
  }
  action reserve = all {
    s.phase == Admitted, s.name != Plain, s' = s.with("phase", Active).with("reserved", 1)
  }
  action seal = all {s.phase == Admitted or s.phase == Active, s' = s.with("phase", Closing)}
  action reap = all {s.phase == Closing, not(s.reaped), s' = s.with("reaped", true)}
  action drain = all {s.phase == Closing, not(s.output), s' = s.with("output", true)}
  action dispose = all {
    s.phase == Closing, s.reaped, s.output,
    s' = s.with("phase", Closed).with("submitted", s.reserved)
  }
  val plain = s.name == Plain and s.phase == Admitted
  val stale = s.phase == Rejected and s.name != Missing
  val unknown = s.name == Missing
  val staleCopy = stale and s.name != Plain and s.live == clean and s.copied != clean
  val plainDrift = s.name == Plain and stale
  val emptyClose = s.name != Plain and s.phase == Closed and s.reserved == 0
  val pending = s.phase == Closing and s.reaped != s.output and s.reserved == 1
  val released = s.submitted == 1
  val Safety = all {
    s.reads iff s.name != Plain,
    unknown implies s.phase == Rejected,
    s.conflict implies s.phase == Rejected,
    s.phase == Rejected implies s.reserved == 0,
    s.name == Plain implies s.reserved == 0,
    plainDrift implies s.changed != s.copied,
    (s.name != Plain and s.phase != Rejected) implies
      (s.verified == clean and not(s.projectAtReload)),
    (s.name != Plain and Set(Validated, Published, Admitted, Active, Closing, Closed).contains(s.phase))
      implies (s.live == clean and s.copied == clean),
    Set(Published, Admitted, Active, Closing, Closed).contains(s.phase)
      implies s.publication == s.copied,
    (s.phase == Admitted or s.reserved > 0) implies s.changed == s.copied,
    s.reserved > 0 implies Set(Active, Closing, Closed).contains(s.phase),
    s.submitted <= s.reserved and s.reserved <= 1,
    released implies (s.phase == Closed and s.reaped and s.output),
    s.phase == Closed implies s.reserved == s.submitted
  }
  action omitSeedStep =
    if (s.phase == Planning) plan(Database)
    else if (s.changed == clean) change(Seed)
    else verify(false)
  action proceed = any {verify(true), reload, capture, preflight, publish, originals}
  action step = any {
    plan(Plain), plan(Database), plan(Queue), plan(Missing), planWithReads(Database, 0, [1,0]),
    change(Project), change(Seed), change(Hook), proceed, proceed, proceed, proceed,
    reserve, reserve, seal, cancelCopy, reap, drain, dispose
  }

  // Directed histories pin down checks at distinct observations.
  action prepare = if (s.phase == Planning) plan(Database) else verify(true)
  action projectStep =
    if (s.phase != Verified) prepare
    else if (s.changed == clean) change(Project)
    else reload
  action staleCopyStep =
    if (s.phase == Loaded and s.changed == clean) change(Seed)
    else if (s.phase == Copied and s.changed != clean) change(Seed)
    else if (s.phase == Planning) plan(Database)
    else proceed
  action liveStep =
    if (s.phase == Copied and s.changed == clean) change(Hook)
    else if (s.phase == Planning) plan(Queue)
    else proceed
  action closeStep(useHandle: bool): bool =
    if (s.phase == Planning) plan(Database)
    else if (s.phase == Verified and s.changed == clean) change(Hook)
    else if (s.phase == Loaded and s.changed.hook) change(Hook)
    else if (s.phase == Published and s.name != Plain and not(useHandle)) cancelCopy
    else if (s.phase == Admitted and useHandle) reserve
    else if (s.phase == Admitted or s.phase == Active) seal
    else if (s.phase != Closing) proceed
    else if (not(s.output)) drain
    else if (not(s.reaped)) reap
    else dispose
  action plainStep =
    if (s.phase == Planning) plan(Plain)
    else if (s.phase == Planned and s.changed == clean) change(Project)
    else closeStep(false)
  action plainDriftStep =
    if (s.phase == Planning) plan(Plain)
    else if (s.phase == Loaded and not(s.changed.project)) change(Project)
    else if (s.phase == Loaded and not(s.changed.seed)) change(Seed)
    else if (s.phase == Copied and s.changed.seed) change(Seed)
    else proceed
  action restoredOriginalStep =
    if (s.phase == Planning) plan(Plain)
    else if (s.phase == Copied and not(s.changed.seed)) change(Seed)
    else if (s.phase == Validated and s.changed.seed) change(Seed)
    else if (s.phase == Verified) reload
    else closeStep(false)

  action publicationEditStep =
    if (s.phase == Planning) plan(Queue)
    else if (s.phase == Validated and s.changed == clean) change(Project)
    else proceed
  action lateEditStep =
    if (s.phase == Planning) plan(Queue)
    else if (s.phase == Published and s.changed == clean) change(Project)
    else proceed
  action conflictStep = planWithReads(Database, 0, [1,0])
  action unknownStep = plan(Missing)
  action verifyStep = if (s.phase == Planned and s.changed == clean) change(Seed) else prepare
  action emptyStep = closeStep(false)
  action reservedStep = closeStep(true)
  action queueStep = if (s.phase == Planning) plan(Queue) else closeStep(true)
}
