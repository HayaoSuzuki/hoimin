import Init.Data.List.SplitOn.Lemmas
import HoiminOracle.ReportPayloadShapeModel

namespace ReleaseOracle.SmokeReportWire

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

inductive ReportObject
  | initialEvent | summary | mutant | outcome | execution | termination | reuse | opaque

def ReportObject.checkedFields : ReportObject → List String
  | .initialEvent => ["kind"]
  | .summary => ["kind", "complete", "exit_code"]
  | .mutant => ["kind", "outcome", "status"]
  | .outcome => ["executed", "reused"]
  | .execution => ["termination", "output_state"]
  | .termination => ["Exit"]
  | .reuse => ["status"]
  | .opaque => []

def uniqueCheckedKeys [DecidableEq α] (checked keys : List α) : Bool :=
  checked.all (fun key => decide (keys.count key ≤ 1))

theorem unique_checked_keys_iff [DecidableEq α] (checked keys : List α) :
    uniqueCheckedKeys checked keys = true ↔ ∀ key ∈ checked, keys.count key ≤ 1 := by
  simp [uniqueCheckedKeys, List.all_eq_true]

theorem duplicated_checked_key_is_rejected [DecidableEq α] (checked before between after : List α)
    (key : α) (checkedKey : key ∈ checked) :
    uniqueCheckedKeys checked (before ++ [key] ++ between ++ [key] ++ after) = false := by
  apply Bool.eq_false_iff.mpr
  intro accepted
  have atMostOne := (unique_checked_keys_iff checked _).1 accepted key checkedKey
  simp only [List.count_append, List.count_cons, List.count_nil, beq_self_eq_true, ite_true] at atMostOne
  omega

theorem inserting_an_unchecked_key_preserves_validation [DecidableEq α]
    (checked before after : List α) (extra : α) (uncheckedKey : extra ∉ checked) :
    uniqueCheckedKeys checked (before ++ [extra] ++ after) =
      uniqueCheckedKeys checked (before ++ after) := by
  apply Bool.eq_iff_iff.mpr
  rw [unique_checked_keys_iff, unique_checked_keys_iff]
  have irrelevant (key : α) (present : key ∈ checked) : extra ≠ key :=
    fun equal => uncheckedKey (equal ▸ present)
  simp only [List.count_append, List.count_cons, List.count_nil, Nat.zero_add]
  exact ⟨fun accepts key present => by simpa [irrelevant key present] using accepts key present,
    fun accepts key present => by simpa [irrelevant key present] using accepts key present⟩

def selectedVariant (members : List (Tag × Payload)) : Option (Tag × Payload) :=
  match members with
  | [member] => some member
  | _ => none

theorem selected_variant_iff (members : List (Tag × Payload)) (tag : Tag) (payload : Payload) :
    selectedVariant members = some (tag, payload) ↔ members = [(tag, payload)] := by
  cases members with
  | nil => simp [selectedVariant]
  | cons member rest =>
    cases rest with
    | nil => simp [selectedVariant]
    | cons next tail => simp [selectedVariant]

theorem multiple_variants_rejected (first second : Tag × Payload) (rest : List (Tag × Payload)) :
    selectedVariant (first :: second :: rest) = none := rfl

theorem membership_can_mistake_a_multi_variant_object_for_a_single_variant
    [DecidableEq Tag] (tag other : Tag) (payload otherPayload : Payload) :
    let members := [(tag, payload), (other, otherPayload)]
    (members.map Prod.fst).contains tag = true ∧ selectedVariant members = none := by
  simp [selectedVariant]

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

inductive ReportInteger
  | integer (value : Int)
  | negativeZero
  | nonInteger (spelling : String)

inductive EvidenceValue
  | text (value : String)
  | number (value : ReportInteger)

inductive EvidenceObject
  | missing
  | nonObject (spelling : String)
  | object (fields : List (String × EvidenceValue))

def unsignedMember (exclusiveUpper : Nat) : EvidenceValue → Bool
  | .number (.integer value) => decide (0 ≤ value ∧ value < (exclusiveUpper : Int))
  | _ => false

def evidenceMembers (object : EvidenceObject) (expected : List String) :
    Option (List (String × EvidenceValue)) :=
  match object with
  | .object fields =>
    let names := fields.map Prod.fst
    if names.length == expected.length && expected.all names.contains then some fields else none
  | _ => none

def validOutputEvidence (output : EvidenceObject) : Bool :=
  (evidenceMembers output ["token", "retained", "observed"]).any fun fields =>
    fields.all fun (name, value) =>
      match name, value with
      | "token", .text _ => true
      | "token", _ => false
      | _, value => unsignedMember (2 ^ 64) value

def validElapsedEvidence (elapsed : EvidenceObject) : Bool :=
  (evidenceMembers elapsed ["secs", "nanos"]).any fun fields =>
    fields.all fun (name, value) =>
      unsignedMember (if name == "secs" then 2 ^ 64 else 1000000000) value

def validExecutionEvidence (output elapsed : EvidenceObject) : Bool :=
  validOutputEvidence output && validElapsedEvidence elapsed

def validResourceMode : EvidenceValue → Bool
  | .text name => name == "hard" || name == "best_effort"
  | _ => false

def validResourceControl (control : EvidenceObject) : Bool :=
  (evidenceMembers control ["mode", "mechanism"]).any fun fields =>
    fields.all fun (name, value) =>
      if name == "mode" then validResourceMode value
      else match value with
        | .text _ => true
        | _ => false

abbrev BaselineTermination := HoiminOracle.ReportPayloadShape.VariantEncoding String ExitCode

def successfulBaselineTermination : BaselineTermination → Bool
  | .tagged tag code => tag == "Exit" && successfulExitCode code
  | _ => false

structure BaselineEvidence where
  termination : Option BaselineTermination
  elapsedMillis : Option EvidenceValue
  resourceMode : Option EvidenceValue
  output : EvidenceObject

def validBaselineEvidence (baseline : BaselineEvidence) : Bool :=
  baseline.termination.any successfulBaselineTermination &&
    baseline.elapsedMillis.any (unsignedMember (2 ^ 64)) &&
    baseline.resourceMode.any validResourceMode && validOutputEvidence baseline.output

theorem resource_mode_requires_a_known_name (value : EvidenceValue) :
    validResourceMode value = true ↔ value = .text "hard" ∨ value = .text "best_effort" := by
  cases value <;> simp [validResourceMode]

theorem successful_baseline_termination_is_exit_zero (termination : BaselineTermination) :
    successfulBaselineTermination termination = true ↔ termination = .tagged "Exit" (.integer 0) := by
  cases termination <;> simp [successfulBaselineTermination, successful_exit_is_integer_zero]

theorem accepted_baseline_requires_successful_exit (baseline : BaselineEvidence)
    (accepted : validBaselineEvidence baseline = true) :
    baseline.termination = some (.tagged "Exit" (.integer 0)) := by
  cases termination : baseline.termination <;>
    simp_all [validBaselineEvidence, successful_baseline_termination_is_exit_zero]

theorem executed_evidence_requires_both_objects (output elapsed : EvidenceObject)
    (accepted : validExecutionEvidence output elapsed = true) :
    (∃ fields, output = .object fields) ∧ (∃ fields, elapsed = .object fields) := by
  cases output <;> cases elapsed <;>
    simp [validExecutionEvidence, validOutputEvidence, validElapsedEvidence, evidenceMembers] at *

theorem integer_member_exact_bounds (exclusiveUpper : Nat) (value : Int) :
    unsignedMember exclusiveUpper (.number (.integer value)) = true ↔
      0 ≤ value ∧ value < (exclusiveUpper : Int) := by
  simp [unsignedMember]

theorem negative_zero_is_not_an_unsigned_member (exclusiveUpper : Nat) :
    unsignedMember exclusiveUpper (.number .negativeZero) = false := rfl

inductive ReadbackInput
  | snapshot | unusable | wrongSource | contradictory | truthy | repeatedSource | missingReason
  deriving DecidableEq

inductive NativeReadback
  | commandFailed
  | invalidJson
  | invalidInputs
  | inputs (observed : List ReadbackInput)
  deriving DecidableEq

def usableSnapshot : NativeReadback := .inputs [.snapshot, .snapshot]

structure ReadbackPlan where
  captured : NativeReadback := usableSnapshot
  replacement : Option NativeReadback := none

def validReadback (observed : NativeReadback) : Bool := observed == usableSnapshot

def observeReadback (plan : ReadbackPlan) (reopenProducer := false) : NativeReadback :=
  if reopenProducer then plan.replacement.getD plan.captured else plan.captured

theorem accepted_readback_requires_two_usable_snapshot_entries (observed : NativeReadback) :
    validReadback observed = true ↔ observed = .inputs [.snapshot, .snapshot] := by
  simp [validReadback, usableSnapshot]

theorem native_validation_of_a_snapshot_is_independent_of_producer_replacement
    (captured : NativeReadback) (before after : Option NativeReadback) :
    observeReadback ⟨captured, before⟩ = observeReadback ⟨captured, after⟩ := rfl

theorem reopening_can_accept_a_replacement_for_a_rejected_snapshot :
    let plan : ReadbackPlan := ⟨.commandFailed, some usableSnapshot⟩
    validReadback (observeReadback plan true) = true ∧
      validReadback (observeReadback plan) = false := by
  exact ⟨rfl, rfl⟩

inductive ReportFileEntry
  | regular | differentBytes | symlinkToRegular | fifo | symlinkToFifo | directory | missing
  deriving DecidableEq

inductive ReportFileObservation
  | matchingBytes | differentBytes | nonRegular | missing | waitingForWriter
  deriving DecidableEq

structure ReportFilePlan where
  opened : ReportFileEntry := .regular
  replacement : Option ReportFileEntry := none

-- The FIFO has no writer. A successful OS open yields the target kind,
-- including when the original path was a symbolic link.
def observeReportFile (plan : ReportFilePlan) (blocking := false) (reopen := false) :
    ReportFileObservation :=
  match if reopen then plan.replacement.getD plan.opened else plan.opened with
  | .regular | .symlinkToRegular => .matchingBytes
  | .differentBytes => .differentBytes
  | .fifo | .symlinkToFifo => if blocking then .waitingForWriter else .nonRegular
  | .directory => .nonRegular
  | .missing => .missing

theorem nonblocking_report_admission_never_waits_for_a_writer (plan : ReportFilePlan) :
    observeReportFile plan ≠ .waitingForWriter := by
  cases plan with
  | mk opened replacement => cases opened <;> simp [observeReportFile]

theorem checking_the_opened_report_ignores_path_replacement
    (opened : ReportFileEntry) (before after : Option ReportFileEntry) :
    observeReportFile ⟨opened, before⟩ = observeReportFile ⟨opened, after⟩ := rfl

theorem reopening_can_accept_regular_replacement_for_opened_fifo :
    let plan : ReportFilePlan := ⟨.fifo, some .regular⟩
    observeReportFile plan = .nonRegular ∧ observeReportFile plan false true = .matchingBytes := by
  exact ⟨rfl, rfl⟩

inductive OutputChannel | stdout | stderr
  deriving DecidableEq

abbrev OutputChunk := OutputChannel × Nat

structure OutputCapture where
  stdoutBytes : Nat := 0
  stderrBytes : Nat := 0
  overflow : Option OutputChannel := none

def captureOutputChunk (limit : Nat) (before : OutputCapture) (chunk : OutputChunk)
    (check := true) : OutputCapture :=
  if before.overflow.isSome then before else
    match chunk with
    | (.stdout, count) =>
      if check && decide (limit < before.stdoutBytes + count) then
        { before with overflow := some .stdout }
      else { before with stdoutBytes := before.stdoutBytes + count }
    | (.stderr, count) =>
      if check && decide (limit < before.stderrBytes + count) then
        { before with overflow := some .stderr }
      else { before with stderrBytes := before.stderrBytes + count }

def outputCapture (limit : Nat) (chunks : List OutputChunk) (check := true) : OutputCapture :=
  chunks.foldl (fun before chunk => captureOutputChunk limit before chunk check) {}

theorem capture_chunk_preserves_both_limits (limit : Nat) (before : OutputCapture) (chunk : OutputChunk)
    (stdoutFits : before.stdoutBytes ≤ limit) (stderrFits : before.stderrBytes ≤ limit) :
    let after := captureOutputChunk limit before chunk
    after.stdoutBytes ≤ limit ∧ after.stderrBytes ≤ limit := by
  rcases chunk with ⟨channel, count⟩
  cases prior : before.overflow with
  | some channel => simp [captureOutputChunk, prior, stdoutFits, stderrFits]
  | none =>
    cases channel with
    | stdout =>
      by_cases overflow : limit < before.stdoutBytes + count
      · simp [captureOutputChunk, prior, overflow, stdoutFits, stderrFits]
      · simp [captureOutputChunk, prior, overflow, Nat.le_of_not_gt overflow, stderrFits]
    | stderr =>
      by_cases overflow : limit < before.stderrBytes + count
      · simp [captureOutputChunk, prior, overflow, stdoutFits, stderrFits]
      · simp [captureOutputChunk, prior, overflow, Nat.le_of_not_gt overflow, stdoutFits]

theorem captured_output_fits_both_limits (limit : Nat) (chunks : List OutputChunk) :
    (outputCapture limit chunks).stdoutBytes ≤ limit ∧ (outputCapture limit chunks).stderrBytes ≤ limit := by
  have preserved (before : OutputCapture) (remaining : List OutputChunk)
      (stdoutFits : before.stdoutBytes ≤ limit) (stderrFits : before.stderrBytes ≤ limit) :
      let after := remaining.foldl (fun state chunk => captureOutputChunk limit state chunk) before
      after.stdoutBytes ≤ limit ∧ after.stderrBytes ≤ limit := by
    induction remaining generalizing before with
    | nil => exact ⟨stdoutFits, stderrFits⟩
    | cons chunk rest ih =>
      obtain ⟨stdoutFits, stderrFits⟩ := capture_chunk_preserves_both_limits limit before chunk stdoutFits stderrFits
      exact ih _ stdoutFits stderrFits
  exact preserved {} chunks (Nat.zero_le _) (Nat.zero_le _)

theorem output_overflow_stops_later_capture (limit : Nat) (before : OutputCapture) (chunk : OutputChunk)
    (channel : OutputChannel) (stopped : before.overflow = some channel) :
    captureOutputChunk limit before chunk = before := by
  simp [captureOutputChunk, stopped]

structure DiagnosticPreview (α : Type) where
  head : List α
  tail : List α
  omitted : Nat

def diagnosticPreview (limit : Nat) (source : List α) : DiagnosticPreview α :=
  if source.length ≤ limit then
    ⟨source, [], 0⟩
  else
    let headSize := limit / 2
    let tailSize := limit - headSize
    ⟨source.take headSize, source.drop (source.length - tailSize), source.length - limit⟩

theorem diagnostic_preview_preserves_counts (limit : Nat) (source : List α) :
    let view := diagnosticPreview limit source
    view.head.length + view.tail.length ≤ limit ∧
      view.head.length + view.tail.length + view.omitted = source.length := by
  by_cases fits : source.length ≤ limit
  · simp [diagnosticPreview, fits]
  · have headFits : limit / 2 ≤ limit := Nat.div_le_self _ _
    have headWithinSource : limit / 2 ≤ source.length := by omega
    simp [diagnosticPreview, fits, List.length_take, List.length_drop,
      Nat.min_eq_left headWithinSource]
    omega

theorem diagnostic_preview_keeps_small_values (limit : Nat) (source : List α)
    (fits : source.length ≤ limit) :
    diagnosticPreview limit source = ⟨source, [], 0⟩ := by
  simp [diagnosticPreview, fits]

theorem diagnostic_preview_slices_before_rendering (limit : Nat) (source : List α)
    (oversized : limit < source.length) :
    diagnosticPreview limit source =
      ⟨source.take (limit / 2), source.drop (source.length - (limit - limit / 2)),
        source.length - limit⟩ := by
  simp [diagnosticPreview, Nat.not_le_of_gt oversized]

end ReleaseOracle.SmokeReportWire
