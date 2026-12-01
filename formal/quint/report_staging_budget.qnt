// The caller owns the final name. Hoimin accounts for the exact staged file
// and each pending write until either deletion or publication is confirmed.
module ReportStagingBudgetModel {
  type Limits = { decoded: int, stored: int, owned: int, reserve: int }
  const LIMITS: Limits

  // The sample excludes this archive from otherOwned and otherPending. The
  // physical free-space sample already reflects existing staged bytes.
  type Sample = { otherOwned: int, otherPending: int, destinationFree: int,
    destinationPending: int, workspaceFree: int, destinationKnown: bool }
  type Reservation = { bytes: int, sample: Sample }
  type Phase = Writing | Stopping | Failed | Published
  type Error = NoError | DecodedLimit | StoredLimit | OwnedLimit | DestinationReserve |
    CapacityUnknown | IoError | Cancelled
  type State = { phase: Phase, decoded: int, staged: int, published: int,
    pending: Reservation, error: Error }

  var s: State

  pure val enough: Sample = { otherOwned: 2, otherPending: 0, destinationFree: 4,
    destinationPending: 0, workspaceFree: 6, destinationKnown: true }
  pure val lowDestination = { ...enough, destinationFree: 2 }
  pure val pendingDestination = { ...enough, destinationPending: 2 }
  pure val busyRun = { ...enough, otherOwned: 4, otherPending: 1 }
  pure val unavailable = { ...enough, destinationKnown: false }
  pure val noReservation: Reservation = { bytes: 0, sample: enough }

  pure def ownedFits(staged: int, bytes: int, sample: Sample): bool =
    sample.otherOwned + sample.otherPending + staged + bytes <= LIMITS.owned

  pure def destinationFits(bytes: int, sample: Sample): bool =
    sample.destinationPending + bytes + LIMITS.reserve <= sample.destinationFree

  action init = s' = { phase: Writing, decoded: 0, staged: 0, published: 0,
    pending: noReservation, error: NoError }

  action idle = s' = s

  // Count JSONL bytes before passing them to the streaming encoder.
  action feed(bytes: int): bool = all {
    s.phase == Writing and s.pending.bytes == 0 and bytes > 0,
    s' = if (bytes > LIMITS.decoded - s.decoded)
      { ...s, phase: Failed, error: DecodedLimit }
    else { ...s, decoded: s.decoded + bytes },
  }

  // Frame headers and final encoder output use this same admission.
  action reserve(bytes: int, sample: Sample, useWorkspaceFree: bool): bool = all {
    s.phase == Writing and s.pending.bytes == 0 and bytes > 0,
    val capacitySample = if (useWorkspaceFree) { ...sample, destinationFree: sample.workspaceFree } else sample
    s' = if (bytes > LIMITS.stored - s.staged)
      { ...s, phase: Failed, error: StoredLimit }
    else if (not(ownedFits(s.staged, bytes, sample))) { ...s, phase: Failed, error: OwnedLimit }
    else if (not(sample.destinationKnown)) { ...s, phase: Failed, error: CapacityUnknown }
    else if (not(destinationFits(bytes, capacitySample)))
      { ...s, phase: Failed, error: DestinationReserve }
    else { ...s, pending: { bytes: bytes, sample: sample } },
  }

  // A failed write can have stored a prefix. Release unused credit while
  // retaining the actual bytes until cleanup.
  action settle(written: int, passed: bool): bool = all {
    s.phase.in(Set(Writing, Stopping)) and s.pending.bytes > 0,
    written >= 0 and written <= s.pending.bytes,
    not(passed) or written == s.pending.bytes,
    val settled = { ...s, staged: s.staged + written, pending: noReservation }
    s' = if (s.phase == Stopping) { ...settled, phase: Failed }
      else if (passed) settled
      else { ...settled, phase: Failed, error: IoError },
  }

  action cancel = all {
    s.phase == Writing,
    s' = { ...s, phase: if (s.pending.bytes == 0) Failed else Stopping, error: Cancelled },
  }

  action cleanup = all {
    s.phase == Failed and s.staged > 0 and s.pending.bytes == 0,
    s' = { ...s, staged: 0 },
  }

  // Confirmation comes from ReportPublication's atomic no-replace commit.
  action observePublication = all {
    s.phase == Writing and s.pending.bytes == 0 and s.staged > 0,
    s' = { ...s, phase: Published, published: s.staged, staged: 0 },
  }

  action step = {
    nondet bytes = Set(1, 2, 4).oneOf()
    nondet sample = Set(enough, lowDestination, pendingDestination, busyRun, unavailable).oneOf()
    any { feed(bytes), reserve(bytes, sample, false), settle(s.pending.bytes, true),
      settle(0, false), settle(1, false), cancel, cleanup, observePublication }
  }

  action destinationRefusalStep = reserve(1, lowDestination, false)
  action useWorkspaceFreeStep = reserve(1, lowDestination, true)

  action cancelledWriteStep = if (s.phase == Writing and s.pending.bytes == 0) reserve(2, enough, false)
    else if (s.phase == Writing) cancel
    else if (s.phase == Stopping) settle(1, false)
    else cleanup

  val rejectedDestination = s.error == DestinationReserve
  val keptCancelledPrefix = s.phase == Failed and s.error == Cancelled and s.staged == 1

  val Safety = all {
    s.decoded >= 0 and s.decoded <= LIMITS.decoded,
    s.staged >= 0 and s.staged + s.pending.bytes <= LIMITS.stored,
    (s.pending.bytes > 0) implies all {
      s.phase.in(Set(Writing, Stopping)),
      s.pending.sample.destinationKnown,
      ownedFits(s.staged, s.pending.bytes, s.pending.sample),
      destinationFits(s.pending.bytes, s.pending.sample),
    },
    (s.phase == Stopping) implies (s.pending.bytes > 0 and s.error == Cancelled),
    (s.phase == Published) implies (s.staged == 0 and s.pending.bytes == 0 and
      s.published > 0 and s.published <= LIMITS.stored),
    (s.published > 0) iff (s.phase == Published),
  }
}

module ReportStagingBudget {
  import ReportStagingBudgetModel(LIMITS = { decoded: 3, stored: 3, owned: 6, reserve: 2 }).*
}
