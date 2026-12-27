import Lean

namespace ReleaseOracle.SmokeManifest

def advance [DecidableEq α] (remaining : Option (List α)) (byte : α) : Option (List α) :=
  remaining.bind fun need =>
    match need with
    | [] => none
    | first :: rest => if first = byte then some rest else none

theorem advance_eq_some [DecidableEq α]
    (remaining : Option (List α)) (byte : α) (rest : List α) :
    advance remaining byte = some rest ↔ remaining = some (byte :: rest) := by
  cases remaining with
  | none => simp [advance]
  | some need =>
    cases need with
    | nil => simp [advance]
    | cons first prior =>
      by_cases equal : first = byte <;> simp [advance, equal]

abbrev Scanner (α : Type) := Bool × Option (List α)
abbrev Reference (α : Type) := Bool × List α

def scan [DecidableEq α] (isBreak : α → Bool) (target : List α) (state : Scanner α) (byte : α) :
    Scanner α :=
  if isBreak byte then (state.1 || decide (state.2 = some []), some target)
  else (state.1, advance state.2 byte)

def reference [DecidableEq α] (isBreak : α → Bool) (target : List α)
    (state : Reference α) (byte : α) : Reference α :=
  if isBreak byte then (state.1 || decide (state.2 = target), [])
  else (state.1, state.2 ++ [byte])

/-- The scanner retains the unmatched suffix only while the record is a prefix. -/
def agrees (target : List α) (state : Scanner α) (spec : Reference α) : Prop :=
  state.1 = spec.1 ∧ ∀ rest, state.2 = some rest ↔ target = spec.2 ++ rest

theorem agrees_step [DecidableEq α] (isBreak : α → Bool) (target : List α)
    (state : Scanner α) (spec : Reference α) (byte : α) (h : agrees target state spec) :
    agrees target (scan isBreak target state byte) (reference isBreak target spec byte) := by
  obtain ⟨found, suffix⟩ := h
  cases delim : isBreak byte
  · simp only [scan, reference, agrees, delim, Bool.false_eq_true, ↓reduceIte]
    refine ⟨found, fun rest => ?_⟩
    rw [advance_eq_some, suffix]
    simp [List.append_assoc]
  · have aligned : (state.2 = some []) = (spec.2 = target) := by
      apply propext
      simpa only [List.append_nil, eq_comm] using suffix []
    simp [scan, reference, agrees, delim, found, aligned, eq_comm]

theorem agrees_fold [DecidableEq α] (isBreak : α → Bool) (target : List α)
    (source : List α) (state : Scanner α) (spec : Reference α) (h : agrees target state spec) :
    agrees target (source.foldl (scan isBreak target) state)
      (source.foldl (reference isBreak target) spec) := by
  induction source generalizing state spec with
  | nil => exact h
  | cons byte tail ih =>
    exact ih _ _ (agrees_step isBreak target state spec byte h)

theorem agrees_output [DecidableEq α] (target : List α) (state : Scanner α) (spec : Reference α)
    (h : agrees target state spec) :
    (state.1 || decide (state.2 = some [])) = (spec.1 || decide (spec.2 = target)) := by
  have aligned : (state.2 = some []) = (spec.2 = target) := by
    apply propext
    simpa only [List.append_nil, eq_comm] using h.2 []
  simp only [h.1, aligned]

theorem scan_matches_reference [DecidableEq α] (isBreak : α → Bool) (target source : List α) :
    let state := source.foldl (scan isBreak target) (false, some target)
    let spec := source.foldl (reference isBreak target) (false, [])
    (state.1 || decide (state.2 = some [])) = (spec.1 || decide (spec.2 = target)) := by
  exact agrees_output target _ _ (agrees_fold isBreak target source _ _ (by simp [agrees]))

theorem reference_matches_records [DecidableEq α] (isBreak : α → Bool)
    (target source : List α) (initial : Reference α) :
    let finished := source.foldl (reference isBreak target) initial
    (finished.1 || decide (finished.2 = target)) = true ↔
      initial.1 = true ∨ target ∈ (source.splitOnP isBreak).modifyHead (initial.2 ++ ·) := by
  induction source generalizing initial with
  | nil =>
    simp only [Bool.or_eq_true, decide_eq_true_eq]
    simp only [List.foldl_nil, List.splitOnP_nil, List.modifyHead_cons, List.append_nil,
      List.mem_cons, List.not_mem_nil, or_false]
    rw [eq_comm (a := initial.2) (b := target)]
  | cons byte tail ih =>
    rcases initial with ⟨found, pending⟩
    cases delim : isBreak byte
    · simp only [List.foldl_cons, reference, delim, Bool.false_eq_true, ↓reduceIte, ih,
        List.splitOnP_cons_eq_ite_modifyHead, List.modifyHead_modifyHead, Function.comp_def,
        List.append_assoc, List.singleton_append]
    · simp only [List.foldl_cons, reference, delim, ↓reduceIte, ih, List.splitOnP_cons_eq_ite_modifyHead,
        List.modifyHead_cons, List.append_nil, List.mem_cons, Bool.or_eq_true, decide_eq_true_eq,
        List.nil_append]
      rw [eq_comm (a := pending) (b := target), or_assoc]
      have idHead : List.modifyHead (fun x : List α => x) = id := List.modifyHead_id
      simp only [idHead, id_eq]

theorem scan_matches_records [DecidableEq α] (isBreak : α → Bool) (target source : List α) :
    let state := source.foldl (scan isBreak target) (false, some target)
    (state.1 || decide (state.2 = some [])) = true ↔ target ∈ source.splitOnP isBreak := by
  have equality := scan_matches_reference isBreak target source
  dsimp only at equality ⊢
  rw [equality]
  have records := reference_matches_records isBreak target source (false, [])
  change _ ↔ (false = true ∨ target ∈ (source.splitOnP isBreak).modifyHead id) at records
  simpa only [List.modifyHead_id, id_eq, Bool.false_eq_true, false_or] using records

def consumeRun [DecidableEq α] (remaining : Option (List α)) (run : List α) : Option (List α) :=
  remaining.bind fun expected =>
    if expected.take run.length = run then some (expected.drop run.length) else none

theorem consumeRun_eq_some [DecidableEq α] (remaining : Option (List α)) (run tail : List α) :
    consumeRun remaining run = some tail ↔ remaining = some (run ++ tail) := by
  cases remaining with
  | none => simp [consumeRun]
  | some expected =>
    constructor
    · intro consumed
      by_cases hasRun : expected.take run.length = run
      · have suffix : expected.drop run.length = tail := by simpa [consumeRun, hasRun] using consumed
        apply congrArg some
        calc
          expected = expected.take run.length ++ expected.drop run.length := (List.take_append_drop _ _).symm
          _ = run ++ tail := by rw [hasRun, suffix]
      · simp [consumeRun, hasRun] at consumed
    · intro same
      injection same with equals
      subst expected
      simp [consumeRun]

theorem foldl_advance_eq_some [DecidableEq α] (run : List α)
    (remaining : Option (List α)) (tail : List α) :
    run.foldl advance remaining = some tail ↔ remaining = some (run ++ tail) := by
  induction run generalizing remaining with
  | nil => simp
  | cons byte rest ih =>
    rw [List.foldl_cons, ih, advance_eq_some, List.cons_append]

theorem consume_run_matches_sequential_reads [DecidableEq α] (run : List α) (remaining : Option (List α)) :
    consumeRun remaining run = run.foldl advance remaining :=
  Option.ext fun tail => (consumeRun_eq_some remaining run tail).trans
    (foldl_advance_eq_some run remaining tail).symm

theorem adjacent_breaks_cannot_add_a_nonempty_row [DecidableEq α]
    (isBreak : α → Bool) (target : List α) (state : Scanner α) (left right : α)
    (nonempty : target ≠ []) (first : isBreak left = true) (second : isBreak right = true) :
    scan isBreak target (scan isBreak target state left) right = scan isBreak target state left := by
  simp [scan, first, second, nonempty]

theorem scan_chunks_equal_flattened_input [DecidableEq α] (isBreak : α → Bool) (target : List α)
    (chunks : List (List α)) (state : Scanner α) :
    chunks.foldl (fun cursor chunk => chunk.foldl (scan isBreak target) cursor) state =
      chunks.flatten.foldl (scan isBreak target) state := by
  induction chunks generalizing state with
  | nil => rfl
  | cons chunk rest ih =>
    rw [List.foldl_cons, List.flatten_cons, List.foldl_append, ih]

private def delimiter (byte : UInt8) : Bool :=
  byte == 13 || byte == 10

def containsRow (chunks : List (List UInt8)) (row : List UInt8) : Bool :=
  let state := chunks.foldl (fun cursor chunk => chunk.foldl (scan delimiter row) cursor)
    (false, some row)
  state.1 || decide (state.2 = some [])

theorem contains_row_iff_exact_delimited_record (chunks : List (List UInt8)) (row : List UInt8) :
    containsRow chunks row = true ↔ row ∈ chunks.flatten.splitOnP delimiter := by
  simp only [containsRow, scan_chunks_equal_flattened_input]
  exact scan_matches_records delimiter row chunks.flatten

end ReleaseOracle.SmokeManifest
