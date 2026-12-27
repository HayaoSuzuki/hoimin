namespace HoiminOracle.ReportArchiveByte

/-- Credits available to a single reader. Review has no aggregate budget.
The decoded counter records only bytes actually forwarded to the caller. -/
structure State where
  file : Nat
  aggregate : Option Nat
  forwarded : Nat := 0
  deriving DecidableEq, Repr

inductive Error
  | fileLimit
  | aggregateLimit
  | sourceError
  deriving DecidableEq, Repr

inductive Pull
  | output (available : Nat)
  | endOfInput
  | sourceError
  deriving DecidableEq, Repr

inductive Verdict
  | received (count : Nat)
  | failed (reason : Error)
  deriving DecidableEq, Repr

def available (state : State) : Nat :=
  min state.file (state.aggregate.getD state.file)

def debit (state : State) (count : Nat) : State :=
  { file := state.file - count
    aggregate := state.aggregate.map (· - count)
    forwarded := state.forwarded + count }

/-- The decoded-budget decision for an active reader. An exhausted allowance
allows one probe byte to distinguish exact EOF. An error in that probe takes
precedence over the overflow diagnostic because it produced no byte. -/
def read (state : State) (capacity : Nat) (pull : Pull) : State × Verdict :=
  if capacity = 0 then (state, .received 0)
  else match pull with
    | .endOfInput => (state, .received 0)
    | .sourceError => (state, .failed .sourceError)
    | .output bytes =>
      if available state = 0 then
        if bytes = 0 then (state, .received 0)
        else (state, .failed (if state.file = 0 then .fileLimit else .aggregateLimit))
      else
        let count := min bytes (min capacity (available state))
        (debit state count, .received count)

/-- The accounting theorem quantifies over all pulls, including sequences that
continue past an error. The archive reader latches errors outside this model. -/
def run (state : State) (reads : List (Nat × Pull)) : State :=
  reads.foldl (fun current (capacity, pull) => (read current capacity pull).1) state

def Conserved (before after : State) : Prop :=
  before.file + before.forwarded = after.file + after.forwarded ∧
  before.aggregate.map (· + before.forwarded) = after.aggregate.map (· + after.forwarded)

private theorem debit_conserves (state : State) (count : Nat)
    (within : count ≤ available state) : Conserved state (debit state count) := by
  have file := Nat.le_trans within (Nat.min_le_left _ _)
  constructor
  · simp only [debit]
    omega
  · cases h : state.aggregate with
    | none => simp [debit, h]
    | some credit =>
      have aggregate := Nat.le_trans within (Nat.min_le_right _ _)
      simp only [h, Option.getD_some] at aggregate
      simp only [debit, h, Option.map_some, Option.some.injEq]
      omega

theorem read_conserves (state : State) (capacity : Nat) (pull : Pull) :
    Conserved state (read state capacity pull).1 := by
  by_cases empty : capacity = 0
  · simp [read, empty, Conserved]
  · cases pull with
    | endOfInput => simp [read, empty, Conserved]
    | sourceError => simp [read, empty, Conserved]
    | output bytes =>
      by_cases exhausted : available state = 0
      · by_cases noBytes : bytes = 0 <;> simp [read, empty, exhausted, noBytes, Conserved]
      · simp only [read, empty, ite_false, exhausted]
        exact debit_conserves _ _ (Nat.le_trans (Nat.min_le_right _ _) (Nat.min_le_right _ _))

theorem run_conserves (state : State) (reads : List (Nat × Pull)) :
    Conserved state (run state reads) := by
  induction reads generalizing state with
  | nil => simp [run, Conserved]
  | cons entry rest ih =>
    have first := read_conserves state entry.1 entry.2
    have tail := ih (read state entry.1 entry.2).1
    exact ⟨first.1.trans tail.1, first.2.trans tail.2⟩

theorem run_respects_file_credit (state : State) (reads : List (Nat × Pull)) :
    (run state reads).forwarded ≤ state.file + state.forwarded := by
  have conserved := (run_conserves state reads).1
  omega

theorem run_respects_aggregate_credit (state : State) (reads : List (Nat × Pull))
    (credit : Nat) (hasCredit : state.aggregate = some credit) :
    (run state reads).forwarded ≤ credit + state.forwarded := by
  have conserved := (run_conserves state reads).2
  cases h : (run state reads).aggregate with
  | none => simp [hasCredit, h] at conserved
  | some remaining =>
    simp [hasCredit, h] at conserved
    omega

theorem exact_eof (state : State) (capacity : Nat) :
    read state capacity .endOfInput = (state, .received 0) := by
  simp [read]

theorem source_error_takes_precedence (state : State) (capacity : Nat)
    (nonempty : capacity ≠ 0) :
    read state capacity .sourceError = (state, .failed .sourceError) := by
  simp [read, nonempty]

theorem file_limit_wins (state : State) (capacity bytes : Nat)
    (nonempty : capacity ≠ 0) (emitted : bytes ≠ 0) (exhausted : state.file = 0) :
    read state capacity (.output bytes) = (state, .failed .fileLimit) := by
  simp [read, available, nonempty, emitted, exhausted]

theorem aggregate_limit_requires_file_credit (state : State) (capacity bytes : Nat)
    (nonempty : capacity ≠ 0) (emitted : bytes ≠ 0) (file : state.file ≠ 0)
    (exhausted : state.aggregate = some 0) :
    read state capacity (.output bytes) = (state, .failed .aggregateLimit) := by
  simp [read, available, nonempty, emitted, file, exhausted]

theorem failed_read_spends_no_decoded_credit (state : State) (capacity : Nat) (pull : Pull)
    (reason : Error) (failed : (read state capacity pull).2 = .failed reason) :
    (read state capacity pull).1 = state := by
  by_cases empty : capacity = 0
  · simp [read, empty]
  · cases pull with
    | endOfInput => simp [read, empty]
    | sourceError => simp [read, empty]
    | output bytes =>
      by_cases exhausted : available state = 0
      · by_cases noBytes : bytes = 0 <;> simp [read, empty, exhausted, noBytes]
      · simp [read, empty, exhausted] at failed

end HoiminOracle.ReportArchiveByte
