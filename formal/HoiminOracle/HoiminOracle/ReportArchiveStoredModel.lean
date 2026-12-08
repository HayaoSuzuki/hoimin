import HoiminOracle.SnapshotReadModel

namespace HoiminOracle.ReportArchiveStored

structure State where
  snapshot : Nat
  credit : Option Nat
  deriving DecidableEq, Repr

inductive Outcome
  | emptyRequest
  | data (bytes : Nat)
  | eof
  | grew
  | shrank
  | interrupted
  | ioError
  | storedLimit
  deriving DecidableEq, Repr

def Outcome.forwarded : Outcome → Nat
  | .data bytes => bytes
  | _ => 0

def Outcome.stopsDrain : Outcome → Bool
  | .data _ | .emptyRequest | .interrupted => false
  | _ => true

structure Observation where
  state : State
  requested : Option Nat
  consumed : Nat
  hashed : Nat
  outcome : Outcome
  deriving DecidableEq, Repr

def capacityForSnapshot (credit : Option Nat) (capacity : Nat) : Nat :=
  match credit with
  | none => capacity
  | some 0 => min capacity 1
  | some (amount + 1) => min capacity (amount + 1)

def outcome (exhausted : Bool) : SnapshotRead.Outcome → Outcome
  | .emptyRequest => .emptyRequest
  | .data bytes => if exhausted then .storedLimit else .data bytes
  | .eof => .eof
  | .grew => .grew
  | .shrank => .shrank
  | .interrupted => .interrupted
  | .ioError => .ioError

/-- A digest update happens after a successful snapshot read. The aggregate
probe can therefore hash one byte that is withheld from the decoder. A growth
probe fails inside the snapshot reader, before the digest update. -/
def read (state : State) (call : SnapshotRead.Call) : Observation :=
  let source := SnapshotRead.read state.snapshot
    { call with capacity := capacityForSnapshot state.credit call.capacity }
  let result := outcome (state.credit == some 0) source.outcome
  ⟨⟨source.remaining, state.credit.map (· - result.forwarded)⟩,
    source.requested, source.consumed, source.outcome.delivered, result⟩

theorem read_respects_credit (state : State) (call : SnapshotRead.Call)
    (credit : Nat) (metered : state.credit = some credit) :
    (read state call).outcome.forwarded ≤ credit := by
  let inner := { call with capacity := capacityForSnapshot state.credit call.capacity }
  have bound := Nat.le_trans (SnapshotRead.delivered_le_consumed state.snapshot inner)
    (SnapshotRead.consumed_le_capacity state.snapshot inner)
  dsimp only [inner] at bound
  unfold read
  cases credit with
  | zero =>
    simp only [metered, beq_self_eq_true]
    cases (SnapshotRead.read state.snapshot
      { call with capacity := capacityForSnapshot (some 0) call.capacity }).outcome <;>
      simp [outcome, Outcome.forwarded]
  | succ n =>
    simp only [metered, capacityForSnapshot] at bound ⊢
    cases h : (SnapshotRead.read state.snapshot
      { call with capacity := min call.capacity (n + 1) }).outcome <;>
      simp_all [outcome, Outcome.forwarded, SnapshotRead.Outcome.delivered] <;> omega

theorem read_conserves_credit (state : State) (call : SnapshotRead.Call) :
    (read state call).state.credit.map (· + (read state call).outcome.forwarded) = state.credit := by
  cases metered : state.credit with
  | none => simp [read, metered]
  | some credit =>
    have fits := read_respects_credit state call credit metered
    -- Project the one step's charge before simplifying the nested options.
    have charged : (read state call).state.credit =
        some (credit - (read state call).outcome.forwarded) := by
      simp [read, metered]
    rw [charged, Option.map_some, Nat.sub_add_cancel fits]

theorem read_conserves_snapshot (state : State) (call : SnapshotRead.Call) :
    (read state call).state.snapshot + (read state call).hashed = state.snapshot :=
  SnapshotRead.delivered_conserves_budget state.snapshot
    { call with capacity := capacityForSnapshot state.credit call.capacity }

theorem growth_wins_at_both_limits (state : State) (capacity bytes : Nat)
    (snapshot : state.snapshot = 0) (exhausted : state.credit = some 0)
    (nonempty : 0 < capacity) (extra : 0 < bytes) :
    let observed := read state ⟨capacity, .available bytes⟩
    observed.outcome = .grew ∧ observed.consumed = 1 ∧ observed.hashed = 0 := by
  have capacityOne : min capacity 1 = 1 := Nat.min_eq_right (by omega)
  have probeOne : min 1 bytes = 1 := Nat.min_eq_left (by omega)
  simp [read, capacityForSnapshot, snapshot, exhausted, capacityOne, probeOne,
    SnapshotRead.read, SnapshotRead.readWith, SnapshotRead.requested,
    outcome, SnapshotRead.Outcome.delivered]

theorem exact_eof_at_both_limits (state : State) (capacity : Nat)
    (snapshot : state.snapshot = 0) (exhausted : state.credit = some 0)
    (nonempty : 0 < capacity) :
    (read state ⟨capacity, .available 0⟩).outcome = .eof := by
  have capacityOne : min capacity 1 = 1 := Nat.min_eq_right (by omega)
  simp [read, capacityForSnapshot, snapshot, exhausted, capacityOne,
    SnapshotRead.read, SnapshotRead.readWith, SnapshotRead.requested, outcome]

theorem aggregate_probe_hashes_but_withholds_the_byte (state : State) (capacity bytes : Nat)
    (unread : 0 < state.snapshot) (exhausted : state.credit = some 0)
    (nonempty : 0 < capacity) (extra : 0 < bytes) :
    let observed := read state ⟨capacity, .available bytes⟩
    observed.outcome = .storedLimit ∧ observed.consumed = 1 ∧ observed.hashed = 1 ∧
      observed.outcome.forwarded = 0 := by
  have capacityOne : min capacity 1 = 1 := Nat.min_eq_right (by omega)
  have snapshotOne : min state.snapshot 1 = 1 := Nat.min_eq_right (by omega)
  have probeOne : min 1 bytes = 1 := Nat.min_eq_left (by omega)
  simp [read, capacityForSnapshot, Nat.ne_of_gt unread, exhausted, capacityOne, snapshotOne,
    probeOne, SnapshotRead.read, SnapshotRead.readWith, SnapshotRead.requested, outcome,
    SnapshotRead.Outcome.delivered, Outcome.forwarded]

def drainConsumed (state : State) : List SnapshotRead.Call → Nat
  | [] => 0
  | call :: rest =>
    let obs := read state call
    obs.consumed + if obs.outcome.stopsDrain then 0 else drainConsumed obs.state rest

private theorem continued_read_accounts_for_consumption (state : State) (call : SnapshotRead.Call)
    (continues : (read state call).outcome.stopsDrain = false) :
    (read state call).consumed + (read state call).state.snapshot = state.snapshot ∧
      (read state call).consumed = (read state call).outcome.forwarded := by
  let inner : SnapshotRead.Call := { call with capacity := capacityForSnapshot state.credit call.capacity }
  let source := SnapshotRead.read state.snapshot inner
  let zero := state.credit == some 0
  change (outcome zero source.outcome).stopsDrain = false at continues
  have active : source.outcome.stopsDrain = false := by
    cases h : source.outcome <;> cases z : zero <;>
      simp_all [SnapshotRead.Outcome.stopsDrain, outcome, Outcome.stopsDrain]
  have delivered : source.outcome.delivered = (outcome zero source.outcome).forwarded := by
    cases h : source.outcome <;> cases z : zero <;>
      simp_all [SnapshotRead.Outcome.delivered, outcome, Outcome.forwarded, Outcome.stopsDrain]
  have physical := SnapshotRead.continued_read_conserves_budget state.snapshot inner active
  have snapshot := SnapshotRead.delivered_conserves_budget state.snapshot inner
  change source.consumed + source.remaining = state.snapshot at physical
  change source.remaining + source.outcome.delivered = state.snapshot at snapshot
  constructor
  · exact physical
  ·
    change source.consumed = (outcome zero source.outcome).forwarded
    omega

private theorem read_consumes_within_credit_plus_probe (state : State) (call : SnapshotRead.Call)
    (credit : Nat) (metered : state.credit = some credit) :
    (read state call).consumed ≤ credit + 1 := by
  have bound := SnapshotRead.consumed_le_capacity state.snapshot
    { call with capacity := capacityForSnapshot state.credit call.capacity }
  have capacity : capacityForSnapshot state.credit call.capacity ≤ credit + 1 := by
    cases credit <;> simp [metered, capacityForSnapshot, Nat.min_le_right] <;> omega
  exact Nat.le_trans bound capacity

/-- Each drain that stops on its first terminal report read can consume at most
one uncharged byte, even if the snapshot and aggregate boundaries coincide. -/
theorem drain_consumes_at_most_one_extra_byte (state : State) (credit : Nat)
    (metered : state.credit = some credit) (calls : List SnapshotRead.Call) :
    drainConsumed state calls ≤ credit + 1 := by
  induction calls generalizing state credit with
  | nil => simp [drainConsumed]
  | cons call rest ih =>
    simp only [drainConsumed]
    have within := read_consumes_within_credit_plus_probe state call credit metered
    split
    · omega
    · rename_i continues
      have accounting := continued_read_accounts_for_consumption state call (by simpa using continues)
      have charged := read_conserves_credit state call
      rw [← accounting.2, metered] at charged
      cases h : (read state call).state.credit with
      | none => simp [h] at charged
      | some remaining =>
        have tail := ih (read state call).state remaining h
        simp [h] at charged
        omega

/-- The descriptor-length bound also applies when the archive has no aggregate
allowance. The final growth probe is the only possible byte beyond it. -/
theorem drain_consumes_at_most_snapshot_plus_probe (state : State)
    (calls : List SnapshotRead.Call) : drainConsumed state calls ≤ state.snapshot + 1 := by
  induction calls generalizing state with
  | nil => simp [drainConsumed]
  | cons call rest ih =>
    simp only [drainConsumed]
    split
    · exact SnapshotRead.individual_read_bound state.snapshot
        { call with capacity := capacityForSnapshot state.credit call.capacity }
    · rename_i continues
      have accounting := continued_read_accounts_for_consumption state call (by simpa using continues)
      have tail := ih (read state call).state
      omega

end HoiminOracle.ReportArchiveStored
