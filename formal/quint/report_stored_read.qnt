// StoredReader composes the progress allowance with the opened descriptor's
// length boundary. The hash is updated between those two layers.
module ReportStoredRead {
  type Reply = Available(int) | Interrupted | IoFailure
  type Outcome = Unopened | Ready | EmptyRequest | Data | Retry | Eof |
    Grew | Shrank | IoError | StoredLimit
  type State = {
    initialSnapshot: int, snapshot: int, metered: bool, initialCredit: int, credit: int,
    readBytes: int, hashBytes: int, delivered: int, outcome: Outcome,
  }

  var s: State

  pure def smaller(a: int, b: int): int = if (a < b) a else b

  pure def reading(outcome: Outcome): bool =
    outcome.in(Set(Ready, EmptyRequest, Data, Retry))

  pure def readAvailable(state: State, capacity: int, bytes: int): State = {
    val atWorkLimit = state.metered and state.credit == 0
    val workCapacity = if (atWorkLimit) 1
      else if (state.metered) smaller(capacity, state.credit) else capacity
    val atSnapshotEnd = state.snapshot == 0
    val requested = if (atSnapshotEnd) 1 else smaller(workCapacity, state.snapshot)
    val consumed = smaller(requested, bytes)
    val hashed = if (atSnapshotEnd) 0 else consumed
    val forwarded = if (atWorkLimit) 0 else hashed
    val result = if (atSnapshotEnd) (if (consumed == 0) Eof else Grew)
      else if (consumed == 0) Shrank
      else if (atWorkLimit) StoredLimit
      else Data
    { ...state, snapshot: state.snapshot - hashed,
      credit: if (state.metered) state.credit - forwarded else state.credit,
      readBytes: state.readBytes + consumed, hashBytes: state.hashBytes + hashed,
      delivered: state.delivered + forwarded, outcome: result }
  }

  pure def observe(state: State, capacity: int, reply: Reply): State =
    if (capacity == 0) { ...state, outcome: EmptyRequest }
    else match reply {
      | Available(bytes) => readAvailable(state, capacity, bytes)
      | Interrupted => { ...state, outcome: Retry }
      | IoFailure => { ...state, outcome: IoError }
    }

  action init = s' = {
    initialSnapshot: 0, snapshot: 0, metered: false, initialCredit: 0, credit: 0,
    readBytes: 0, hashBytes: 0, delivered: 0, outcome: Unopened,
  }

  action begin(snapshot: int, metered: bool, credit: int): bool = all {
    s.outcome == Unopened and snapshot >= 0 and credit >= 0,
    s' = { ...s, initialSnapshot: snapshot, snapshot: snapshot,
      metered: metered, initialCredit: credit, credit: credit, outcome: Ready },
  }

  action pull(capacity: int, reply: Reply): bool = all {
    reading(s.outcome) and capacity >= 0,
    match reply {
      | Available(bytes) => bytes >= 0
      | _ => true
    },
    s' = observe(s, capacity, reply),
  }

  action step = {
    nondet snapshot = 0.to(4).oneOf()
    nondet metered = Set(false, true).oneOf()
    nondet credit = 0.to(3).oneOf()
    nondet capacity = Set(0, 1, 2, 4).oneOf()
    nondet reply = Set(Available(0), Available(1), Available(4), Interrupted, IoFailure).oneOf()
    any { begin(snapshot, metered, credit), pull(capacity, reply) }
  }

  action boundaryScenario(snapshot: int, last: Reply): bool =
    if (s.outcome == Unopened) begin(snapshot, true, 2)
    else if (s.delivered == 0) pull(4, Available(4))
    else pull(4, last)

  action growthAtLimitStep = boundaryScenario(2, Available(4))
  action exactAtLimitStep = boundaryScenario(2, Available(0))
  action storedLimitStep = boundaryScenario(4, Available(4))
  action shrinkAtLimitStep = boundaryScenario(4, Available(0))

  // Negative control: claiming EOF at an exhausted aggregate without probing.
  action skipsProbeStep =
    if (reading(s.outcome) and s.metered and s.credit == 0)
      s' = { ...s, outcome: Eof }
    else storedLimitStep

  val Safety = all {
    s.snapshot >= 0, s.credit >= 0, s.delivered >= 0,
    s.snapshot + s.hashBytes == s.initialSnapshot,
    s.metered implies (s.credit + s.delivered == s.initialCredit),
    s.delivered <= s.hashBytes and s.hashBytes <= s.readBytes,
    s.readBytes <= s.delivered + 1,
    (s.outcome == Eof) implies (s.snapshot == 0 and s.readBytes == s.delivered),
    (s.outcome == Grew) implies
      (s.snapshot == 0 and s.readBytes == s.hashBytes + 1 and s.hashBytes == s.delivered),
    (s.outcome == StoredLimit) implies
      (s.metered and s.credit == 0 and s.readBytes == s.hashBytes and s.hashBytes == s.delivered + 1),
    (s.outcome.in(Set(Grew, StoredLimit))) iff (s.readBytes > s.delivered),
  }
}
