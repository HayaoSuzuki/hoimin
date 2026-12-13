// Assembly takes the lock claims from validated reports and rehashes the
// release inventory before accepting a manifest.
module SbomAssembly {
  type Claim = Captured | Different | Malformed | OtherMalformed | NoClaim
  type Asset = OriginalAsset | DifferentAsset | EmptyAsset | MissingAsset | FifoAsset
  type Payload = { lock: Claim, graphOK: bool, declaredAsset: Asset }
  type Document = Json(Payload) | BadJson | EmptyReport | MissingReport | FifoReport
  type Pair = { checkedReport: Document, checkedAsset: Asset, lockRead: Document,
    hashedReport: Document, hashedAsset: Asset, reportPassedProbe: bool, assetPassedProbe: bool }
  type Phase = Idle | Validating | SamplingLock | ComparingLocks | Hashing | Done
  type Mode = WriteManifest | VerifyHashed | VerifyChecked | VerifyMissing
  type Scenario = Stable | GraphReplaced | AssetReplaced | MalformedConsensus | DifferentMalformed |
    DifferentClaims | DisagreeAtValidation | BadJsonAtHash | MissingAtLockRead | ClaimRemoved | InvalidAtValidation |
    RemovedAfterProbe | EmptyAtProbe | EmptyAfterProbe |
    FifoAtReportRead | FifoAtAssetValidation | ReportFifoAfterProbe | AssetFifoAfterProbe
  type Outcome = Pending | InvalidReport | UnreadableLock | DifferentLocks | UnreadableHash |
    ChangedAfterValidation | ManifestMismatch | Accepted | WaitingForWriter
  type State = { phase: Phase, input: Scenario, index: int, claims: Set[Claim],
    outcome: Outcome, hashed: int, mode: Mode }

  var s: State
  pure val original = Json({ lock: Captured, graphOK: true, declaredAsset: OriginalAsset })
  pure def report(claim: Claim): Document = Json({ lock: claim, graphOK: true, declaredAsset: OriginalAsset })
  pure val brokenGraph = Json({ lock: Captured, graphOK: false, declaredAsset: OriginalAsset })
  pure val regular: Pair = { checkedReport: original, checkedAsset: OriginalAsset,
    lockRead: original, hashedReport: original, hashedAsset: OriginalAsset,
    reportPassedProbe: true, assetPassedProbe: true }
  pure def first(pair: Pair): List[Pair] = [pair, regular, regular, regular, regular, regular]
  pure def six(pair: Pair): List[Pair] = [pair, pair, pair, pair, pair, pair]
  pure def observations(input: Scenario): List[Pair] = match input {
    | Stable => first(regular)
    | GraphReplaced => first({ ...regular, lockRead: brokenGraph, hashedReport: brokenGraph })
    | AssetReplaced => first({ ...regular, hashedAsset: DifferentAsset })
    | MalformedConsensus => six({ ...regular, lockRead: report(Malformed) })
    | DifferentMalformed => six({ ...regular, lockRead: report(Malformed) })
      .replaceAt(0, { ...regular, lockRead: report(OtherMalformed) })
    | DifferentClaims => first({ ...regular, lockRead: report(Different) })
    | DisagreeAtValidation => first({ ...regular, checkedReport: report(Different), hashedReport: report(Different) })
    | BadJsonAtHash => first({ ...regular, hashedReport: BadJson })
    | MissingAtLockRead => first({ ...regular, lockRead: MissingReport })
    | ClaimRemoved => first({ ...regular, lockRead: report(NoClaim) })
    | InvalidAtValidation => first({ ...regular, checkedReport: brokenGraph })
    | RemovedAfterProbe => first({ ...regular, hashedAsset: MissingAsset })
    | EmptyAtProbe => first({ ...regular, hashedReport: EmptyReport, reportPassedProbe: false })
    | EmptyAfterProbe => first({ ...regular, hashedAsset: EmptyAsset })
    | FifoAtReportRead => first({ ...regular, checkedReport: FifoReport })
    | FifoAtAssetValidation => first({ ...regular, checkedAsset: FifoAsset })
    | ReportFifoAfterProbe => first({ ...regular, hashedReport: FifoReport })
    | AssetFifoAfterProbe => first({ ...regular, hashedAsset: FifoAsset })
  }

  val pairs = observations(s.input)

  pure def valid(document: Document, asset: Asset): bool = match document {
    | Json(payload) => payload.graphOK and asset != MissingAsset and asset != FifoAsset
      and payload.declaredAsset == asset
      and payload.lock.in(Set(Captured, Different))
    | _ => false
  }

  pure def sample(document: Document): Claim = match document {
    | Json(payload) => payload.lock
    | _ => NoClaim
  }

  pure def agrees(locked: Set[Claim]): bool = locked.size() == 1

  pure def hashable(pair: Pair): bool =
    pair.reportPassedProbe and pair.assetPassedProbe
      and not(pair.hashedReport.in(Set(MissingReport, EmptyReport, FifoReport)))
      and not(pair.hashedAsset.in(Set(MissingAsset, EmptyAsset, FifoAsset)))

  pure def sameBytes(pair: Pair): bool =
    pair.hashedReport == pair.checkedReport
      and pair.hashedAsset == pair.checkedAsset

  pure def manifestMatches(mode: Mode, pairs: List[Pair]): bool = match mode {
    | VerifyMissing => false
    | VerifyChecked => pairs.indices().forall(i => sameBytes(pairs.nth(i)))
    | _ => true
  }

  action init = s' = { phase: Idle, input: Stable, index: 0, claims: Set(), outcome: Pending,
    hashed: 0, mode: WriteManifest }

  action startWith(input: Scenario, mode: Mode): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Validating, input: input, mode: mode },
  }

  action start(input: Scenario): bool = startWith(input, WriteManifest)

  action validateWithOpen(nonblocking: bool): bool = all {
    s.phase == Validating,
    val pair = pairs.nth(s.index)
    val reachesFifo = match pair.checkedReport {
      | Json(_) => pair.checkedAsset == FifoAsset
      | FifoReport => true
      | _ => false
    }
    s' = if (not(nonblocking) and reachesFifo) { ...s, phase: Done, outcome: WaitingForWriter }
      else if (valid(pair.checkedReport, pair.checkedAsset)) { ...s, phase: SamplingLock }
      else { ...s, phase: Done, outcome: InvalidReport },
  }

  action validateNext = validateWithOpen(true)

  action sampleNext(useValidationRead: bool): bool = all {
    s.phase == SamplingLock,
    val pair = pairs.nth(s.index)
    val claim = sample(if (useValidationRead) pair.checkedReport else pair.lockRead)
    s' = if (claim == NoClaim) { ...s, phase: Done, outcome: UnreadableLock }
      else { ...s, phase: if (s.index + 1 == pairs.length()) ComparingLocks else Validating,
        index: s.index + 1, claims: s.claims.union(Set(claim)) },
  }

  action compareLocks = all {
    s.phase == ComparingLocks,
    s' = if (agrees(s.claims)) { ...s, phase: Hashing }
      else { ...s, phase: Done, outcome: DifferentLocks },
  }

  action hashWithOpen(useValidationRead: bool, nonblocking: bool): bool = all {
    s.phase == Hashing,
    val pair = pairs.nth(s.hashed)
    val reachesFifo = (pair.reportPassedProbe and pair.hashedReport == FifoReport)
      or (pair.assetPassedProbe and pair.hashedAsset == FifoAsset)
    s' = if (not(nonblocking) and reachesFifo) { ...s, phase: Done, outcome: WaitingForWriter }
      else if (not(hashable(pair))) { ...s, phase: Done, outcome: UnreadableHash }
      else if (s.hashed + 1 == pairs.length()) { ...s, phase: Done, hashed: s.hashed + 1,
        outcome: if (useValidationRead and not(pairs.indices().forall(i => sameBytes(pairs.nth(i)))))
          ChangedAfterValidation
        else if (manifestMatches(s.mode, pairs)) Accepted else ManifestMismatch }
      else { ...s, hashed: s.hashed + 1 },
  }

  action hashNext(useValidationRead: bool): bool = hashWithOpen(useValidationRead, true)

  action advance(useValidationRead: bool): bool = match s.phase {
    | Validating => validateNext
    | SamplingLock => sampleNext(useValidationRead)
    | ComparingLocks => compareLocks
    | Hashing => hashNext(useValidationRead)
    | _ => s' = s
  }

  pure val cases = Set(Stable, GraphReplaced, AssetReplaced, MalformedConsensus, DifferentMalformed,
    DifferentClaims, DisagreeAtValidation, BadJsonAtHash, MissingAtLockRead, ClaimRemoved, InvalidAtValidation,
    RemovedAfterProbe, EmptyAtProbe, EmptyAfterProbe,
    FifoAtReportRead, FifoAtAssetValidation, ReportFifoAfterProbe, AssetFifoAfterProbe)

  action step = if (s.phase == Idle) {
    nondet input = cases.oneOf()
    nondet mode = Set(WriteManifest, VerifyHashed, VerifyChecked, VerifyMissing).oneOf()
    startWith(input, mode)
  } else advance(true)

  action scenario(input: Scenario): bool = if (s.phase == Idle) start(input) else advance(true)
  action stableStep = scenario(Stable)
  action graphReplacementStep = scenario(GraphReplaced)
  action changedAssetStep = scenario(AssetReplaced)
  action malformedConsensusStep = scenario(MalformedConsensus)
  action splitConsensusStep = scenario(DisagreeAtValidation)
  action badJsonAtHashStep = scenario(BadJsonAtHash)
  action emptyAfterProbeStep = scenario(EmptyAfterProbe)
  action fifoAtValidationStep = scenario(FifoAtAssetValidation)
  action fifoAfterProbeStep = scenario(AssetFifoAfterProbe)
  action verifyReplacementStep =
    if (s.phase == Idle) startWith(GraphReplaced, VerifyHashed) else advance(true)
  action verifyEarlierManifestStep =
    if (s.phase == Idle) startWith(GraphReplaced, VerifyChecked) else advance(true)
  action trustsUncheckedAssetStep = if (s.phase == Idle) start(AssetReplaced) else advance(false)
  action blocksOnReplacementFifoStep = match s.phase {
    | Idle => start(AssetFifoAfterProbe)
    | Hashing => hashWithOpen(true, false)
    | _ => advance(true)
  }

  val Binding = s.outcome == Accepted implies pairs.indices().forall(i => {
    val pair = pairs.nth(i)
    valid(pair.hashedReport, pair.hashedAsset) and s.claims.contains(sample(pair.hashedReport))
  })

  val Safety = all {
    s.outcome != WaitingForWriter,
    s.hashed <= s.index and s.index <= pairs.length(),
    s.claims == pairs.slice(0, s.index).indices().map(i => sample(pairs.nth(i).checkedReport)),
    (s.phase == Done) iff s.outcome != Pending,
    (s.phase == Hashing or s.outcome == Accepted) implies
      (s.index == pairs.length() and agrees(s.claims)),
    (s.outcome == Accepted) implies
      (s.hashed == pairs.length() and manifestMatches(s.mode, pairs)
        and pairs.indices().forall(i => hashable(pairs.nth(i)))),
    Binding,
  }
}
