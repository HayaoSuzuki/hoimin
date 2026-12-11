import Init.Omega

/- The report envelope at frame boundaries. A valid data frame can emit zero
bytes. Stored and decoded byte budgets are modeled separately. -/
namespace HoiminOracle.ReportArchiveFrame

namespace DataHeader

def windowLimit : Nat := 2 ^ 23

def descriptorWindow (descriptor : Nat) : Nat :=
  let base := 2 ^ (10 + descriptor / 8)
  base + base / 8 * (descriptor % 8)

theorem descriptor_fits_iff (descriptor : UInt8) :
    descriptorWindow descriptor.toNat ≤ windowLimit ↔ descriptor.toNat ≤ 0x68 := by
  generalize descriptor.toNat = value
  by_cases smaller : value / 8 < 13
  · let base := 2 ^ (10 + value / 8)
    have smallerBase : base ≤ 2 ^ 22 := Nat.pow_le_pow_right (by decide) (by omega)
    have extra : base / 8 * (value % 8) ≤ base := calc
      _ ≤ base / 8 * 8 := Nat.mul_le_mul_left _ (by omega)
      _ ≤ base := Nat.div_mul_le_self base 8
    have fits : descriptorWindow value ≤ windowLimit := calc
      descriptorWindow value = base + base / 8 * (value % 8) := rfl
      _ ≤ 2 ^ 22 + 2 ^ 22 := Nat.add_le_add smallerBase (Nat.le_trans extra smallerBase)
      _ = windowLimit := by decide
    have cutoff : value ≤ 0x68 := by omega
    simp [fits, cutoff]
  · by_cases equal : value / 8 = 13
    · rw [descriptorWindow, equal]
      change 8388608 + 1048576 * (value % 8) ≤ 8388608 ↔ value ≤ 0x68
      omega
    · have largerBase : 2 ^ 24 ≤ 2 ^ (10 + value / 8) :=
        Nat.pow_le_pow_right (by decide) (by omega)
      have noFit : ¬ descriptorWindow value ≤ windowLimit := by
        intro fits
        have bound : 2 ^ 24 ≤ windowLimit := calc
          _ ≤ 2 ^ (10 + value / 8) := largerBase
          _ ≤ descriptorWindow value := Nat.le_add_right _ _
          _ ≤ windowLimit := fits
        exact (by decide : ¬ 2 ^ 24 ≤ windowLimit) bound
      have beyond : ¬ value ≤ 0x68 := by omega
      simp [noFit, beyond]

structure Layout where
  singleSegment : Bool
  dictionaryBytes : Nat
  sizeBytes : Nat

def layout (descriptor : UInt8) : Layout :=
  let value := descriptor.toNat
  let singleSegment := value / 32 % 2 == 1
  let dictionaryBytes := match value % 4 with | 0 => 0 | 1 => 1 | 2 => 2 | _ => 4
  let sizeBytes := match value / 64 with
    | 0 => if singleSegment then 1 else 0
    | 1 => 2
    | 2 => 4
    | _ => 8
  { singleSegment, dictionaryBytes, sizeBytes }

def Layout.windowBytes (header : Layout) : Nat :=
  if header.singleSegment then 0 else 1

def Layout.fieldBytes (header : Layout) : Nat :=
  header.windowBytes + header.dictionaryBytes + header.sizeBytes

theorem layout_fits_header_buffer (descriptor : UInt8) :
    5 + (layout descriptor).fieldBytes ≤ 18 := by
  have window : (layout descriptor).windowBytes ≤ 1 := by
    unfold Layout.windowBytes
    split <;> decide
  have dictionary : (layout descriptor).dictionaryBytes ≤ 4 := by
    simp only [layout]
    split <;> decide
  have size : (layout descriptor).sizeBytes ≤ 8 := by
    simp only [layout]
    split <;> first | decide | split <;> decide
  unfold Layout.fieldBytes
  omega

def Layout.dictionaryField (header : Layout) (fields : List UInt8) : List UInt8 :=
  (fields.drop header.windowBytes).take header.dictionaryBytes

def littleEndian : List UInt8 → Nat
  | [] => 0
  | byte :: rest => byte.toNat + 256 * littleEndian rest

def Layout.window (header : Layout) (fields : List UInt8) : Nat :=
  if header.singleSegment then
    littleEndian ((fields.drop header.dictionaryBytes).take header.sizeBytes)
      + if header.sizeBytes == 2 then 256 else 0
  else descriptorWindow (fields.headD 0).toNat

inductive Admission
  | truncated
  | dictionary
  | windowLimit
  | admitted (headerBytes : Nat)
  deriving DecidableEq, Repr

-- Input starts after the data-frame magic. The stored header length includes it.
def admit (bytes : List UInt8) (limit := windowLimit) : Admission :=
  match bytes with
  | [] => .truncated
  | descriptor :: fields =>
    let header := layout descriptor
    if fields.length < header.fieldBytes then .truncated
    else if (header.dictionaryField fields).any (· != 0) then .dictionary
    else if header.window fields > limit then .windowLimit
    else .admitted (5 + header.fieldBytes)

theorem admitted_header_fits (descriptor : UInt8) (fields : List UInt8) (length : Nat)
    (admitted : admit (descriptor :: fields) = .admitted length) :
    let header := layout descriptor
    header.fieldBytes ≤ fields.length ∧ (header.dictionaryField fields).any (· != 0) = false ∧
      header.window fields ≤ windowLimit ∧ length = 5 + header.fieldBytes := by
  simp only [admit] at admitted
  split at admitted
  · contradiction
  · split at admitted
    · contradiction
    · split at admitted
      · contradiction
      · simp_all <;> assumption

theorem missing_fields_precede_dictionary_and_window_checks (descriptor : UInt8) (fields : List UInt8)
    (short : fields.length < (layout descriptor).fieldBytes) :
    admit (descriptor :: fields) = .truncated := by
  simp [admit, short]

theorem dictionary_precedes_window_check (descriptor : UInt8) (fields : List UInt8)
    (complete : (layout descriptor).fieldBytes ≤ fields.length)
    (dictionary : ((layout descriptor).dictionaryField fields).any (· != 0) = true) :
    admit (descriptor :: fields) = .dictionary := by
  simp [admit, Nat.not_lt.mpr complete, dictionary]

end DataHeader

inductive Frame
  | data (bytes : Nat)
  | skippable
  | dictionary
  | oversizedWindow
  | invalid
  deriving DecidableEq, Repr

inductive Event
  | frame (value : Frame)
  | eof
  deriving DecidableEq, Repr

inductive Outcome
  | reading
  | complete
  | noDataFrame
  | frameLimit
  | dictionary
  | windowLimit
  | invalid
  deriving DecidableEq, Repr

structure State where
  frames : Nat := 0
  decodedBytes : Nat := 0
  sawData : Bool := false
  outcome : Outcome := .reading
  deriving DecidableEq, Repr

def initial : State := {}

def step (limit : Nat) (state : State) (event : Event) : State :=
  if state.outcome ≠ .reading then state
  else match event with
    | .eof => { state with outcome := if state.sawData then .complete else .noDataFrame }
    | .frame frame =>
      if state.frames < limit then
        let charged := { state with frames := state.frames + 1 }
        match frame with
        | .data bytes =>
          { charged with decodedBytes := state.decodedBytes + bytes, sawData := true }
        | .skippable => charged
        | .dictionary => { charged with outcome := .dictionary }
        | .oversizedWindow => { charged with outcome := .windowLimit }
        | .invalid => { charged with outcome := .invalid }
      else { state with outcome := .frameLimit }

def run (limit : Nat) (events : List Event) : State :=
  events.foldl (step limit) initial

def Safe (limit : Nat) (state : State) : Prop :=
  state.frames ≤ limit ∧ (state.outcome = .complete → state.sawData = true)

theorem step_safe (limit : Nat) (state : State) (event : Event)
    (safe : Safe limit state) : Safe limit (step limit state event) := by
  by_cases terminal : state.outcome ≠ .reading
  · simpa [step, terminal] using safe
  · have reading : state.outcome = .reading := by simpa using terminal
    have bound := safe.1
    cases event with
    | eof =>
      cases h : state.sawData <;> simp [step, Safe, reading, h, bound]
    | frame frame =>
      by_cases credit : state.frames < limit
      · have charged : state.frames + 1 ≤ limit := credit
        cases frame <;> simp [step, Safe, reading, credit, charged]
      · simp [step, Safe, reading, credit, bound]

theorem run_safe (limit : Nat) (events : List Event) : Safe limit (run limit events) := by
  have fold_safe (state : State) (trace : List Event) (safe : Safe limit state) :
      Safe limit (trace.foldl (step limit) state) := by
    induction trace generalizing state with
    | nil => exact safe
    | cons event rest ih => exact ih _ (step_safe limit state event safe)
  exact fold_safe initial events (by simp [Safe, initial])

theorem terminal_absorbs (limit : Nat) (state : State) (events : List Event)
    (terminal : state.outcome ≠ .reading) :
    events.foldl (step limit) state = state := by
  induction events with
  | nil => rfl
  | cons event rest ih => simpa [List.foldl, step, terminal] using ih

theorem at_limit_rejects_before_inspecting_header (limit : Nat) (state : State)
    (reading : state.outcome = .reading) (full : state.frames = limit) (frame : Frame) :
    step limit state (.frame frame) = { state with outcome := .frameLimit } := by
  simp [step, reading, full]

theorem at_eof_requires_data_and_spends_no_credit (limit : Nat) (state : State)
    (reading : state.outcome = .reading) :
    step limit state .eof =
      { state with outcome := if state.sawData then .complete else .noDataFrame } := by
  simp [step, reading]

theorem reading_frame_cannot_complete (limit : Nat) (state : State) (frame : Frame)
    (reading : state.outcome = .reading) :
    (step limit state (.frame frame)).outcome ≠ .complete := by
  by_cases credit : state.frames < limit <;>
    cases frame <;> simp [step, reading, credit]

theorem oversized_window_leaves_decoded_prefix (limit : Nat) (state : State)
    (reading : state.outcome = .reading) (credit : state.frames < limit) :
    step limit state (.frame .oversizedWindow) =
      { state with frames := state.frames + 1, outcome := .windowLimit } := by
  simp [step, reading, credit]

end HoiminOracle.ReportArchiveFrame
