/- The report envelope at frame boundaries. A valid data frame can emit zero
bytes. The model assumes the stored, decoded, and window budgets have room.
It covers malformed headers, leaving decoder internals and JSONL validation
to their own contracts. -/
namespace HoiminOracle.ReportArchiveFrame

inductive Frame
  | data (bytes : Nat)
  | skippable
  | dictionary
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

end HoiminOracle.ReportArchiveFrame
