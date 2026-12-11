import Init.Data.List.SplitOn.Lemmas

namespace HoiminOracle.SmokeReportWire

abbrev Wire := List UInt8

-- Python text-mode pipes translate CRLF and CR to LF before returning stdout.
def universalNewlines : Wire → Wire
  | 13 :: 10 :: rest => 10 :: universalNewlines rest
  | 13 :: rest => 10 :: universalNewlines rest
  | byte :: rest => byte :: universalNewlines rest
  | [] => []

inductive Frame
  | complete (decoded : Wire)
  | truncated
  | trailing
  | invalid
  deriving DecidableEq, Repr

def accepts (stdout : Wire) (frame : Frame) (completedRun : Bool)
    (textPipe := false) : Bool :=
  match frame with
  | .complete decoded =>
    completedRun && (if textPipe then universalNewlines stdout else stdout) == decoded
  | _ => false

theorem acceptance_characterizes_exact_report_bytes (stdout : Wire) (frame : Frame) (completedRun : Bool) :
    accepts stdout frame completedRun = true ↔ completedRun = true ∧ frame = .complete stdout := by
  cases frame <;> simp [accepts]
  exact fun _ => eq_comm

theorem text_pipes_can_accept_different_wire_bytes :
    accepts [13, 10] (.complete [10]) true true = true ∧
      accepts [13, 10] (.complete [10]) true = false := by decide

theorem text_pipes_can_refuse_identical_wire_bytes :
    accepts [13, 10] (.complete [13, 10]) true true = false ∧
      accepts [13, 10] (.complete [13, 10]) true = true := by decide

def recordDelimiter (character : Char) : Bool :=
  character == '\r' || character == '\n'

-- The characters recognized by Python's str.splitlines.
def unicodeLineDelimiter (character : Char) : Bool :=
  ([10, 13, 11, 12, 28, 29, 30, 0x85, 0x2028, 0x2029] : List Nat).contains character.toNat

def records (characters : List Char) (unicodeLines := false) : List (List Char) :=
  List.splitOnPTR (if unicodeLines then unicodeLineDelimiter else recordDelimiter) characters

theorem record_without_physical_ending_is_intact (row : List Char)
    (noEnding : ∀ c ∈ row, recordDelimiter c = false) : records row = [row] := by
  simpa [records, List.splitOnP_eq_splitOnPTR] using List.splitOnP_eq_singleton noEnding

theorem physical_ending_separates_records (row rest : List Char) (ending : Char)
    (noEnding : ∀ c ∈ row, recordDelimiter c = false)
    (isEnding : recordDelimiter ending = true) :
    records (row ++ ending :: rest) = row :: records rest := by
  simpa [records, List.splitOnP_eq_splitOnPTR] using
    List.splitOnP_append_cons_of_forall_mem noEnding ending isEnding rest

-- CR and LF have already been consumed by records.
def blankRecord (row : List Char) : Bool :=
  row.all fun c => c == ' ' || c == '\t'

theorem blank_record_iff_spaces_and_tabs (row : List Char) :
    blankRecord row = true ↔ ∀ c ∈ row, c = ' ' ∨ c = '\t' := by
  simp [blankRecord, List.all_eq_true, Bool.or_eq_true]

theorem nonblank_record_survives_filtering (row rest : List Char) (ending : Char)
    (noEnding : ∀ c ∈ row, recordDelimiter c = false)
    (isEnding : recordDelimiter ending = true) (nonblank : blankRecord row = false) :
    (records (row ++ ending :: rest)).filter (fun part => !blankRecord part) =
      row :: (records rest).filter (fun part => !blankRecord part) := by
  rw [physical_ending_separates_records row rest ending noEnding isEnding]
  simp [nonblank]

inductive NonstandardConstant
  | nan
  | infinity
  | negativeInfinity

def NonstandardConstant.spelling : NonstandardConstant → String
  | .nan => "NaN"
  | .infinity => "Infinity"
  | .negativeInfinity => "-Infinity"

-- This projection tracks value tokens inside a JSON record, including inside
-- fields the smoke test never inspects.
inductive ValueToken
  | text (value : String)
  | exponentNumber (negative : Bool) (coefficient exponent : Nat)
  | nullValue
  | nonstandard (constant : NonstandardConstant)

def ValueToken.hasStandardSyntax : ValueToken → Bool
  | .nonstandard _ => false
  | _ => true

def standardValues (tokens : List ValueToken) : Bool :=
  tokens.all ValueToken.hasStandardSyntax

theorem standard_values_iff_no_bare_constant (tokens : List ValueToken) :
    standardValues tokens = true ↔ ∀ constant, ValueToken.nonstandard constant ∉ tokens := by
  simp only [standardValues, List.all_eq_true]
  constructor
  · intro standard constant present
    have checked := standard _ present
    simp [ValueToken.hasStandardSyntax] at checked
  · intro absent token present
    cases token with
    | nonstandard constant => exact False.elim (absent constant present)
    | text | exponentNumber | nullValue => rfl

theorem quoting_a_constant_preserves_standard_values (constant : NonstandardConstant)
    (before after : List ValueToken) :
    standardValues (before ++ ValueToken.text constant.spelling :: after) =
      (standardValues before && standardValues after) := by
  simp [standardValues, List.all_append, ValueToken.hasStandardSyntax]

-- Keep JSON number spellings that have the same numeric value distinct.
inductive ExitCode
  | integer (value : Int)
  | negativeZero
  | decimalZero
  | exponentZero
  | falseValue
  | nullValue
  deriving DecidableEq

def successfulExitCode : ExitCode → Bool
  | .integer value => value == 0
  | _ => false

def conclusiveExitCode : ExitCode → Bool
  | .integer value => decide (-(2 ^ 31) ≤ value ∧ value < 2 ^ 31)
  | _ => false

theorem successful_exit_is_integer_zero (code : ExitCode) :
    successfulExitCode code = true ↔ code = .integer 0 := by
  cases code <;> simp [successfulExitCode]

theorem conclusive_exit_fits_i32 (code : ExitCode) :
    conclusiveExitCode code = true ↔
      ∃ value : Int, code = .integer value ∧ -(2 ^ 31) ≤ value ∧ value < 2 ^ 31 := by
  cases code <;> simp [conclusiveExitCode]

end HoiminOracle.SmokeReportWire
