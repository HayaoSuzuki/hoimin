/- The model takes ZIP member names and the headers emitted by Python's email
parser as inputs. It retains occurrence counts and license bytes. -/
namespace ReleaseOracle.WheelValidation

abbrev Header := String × String

inductive Payload
  | bytes (contents : List UInt8)
  | metadata (headers : List Header)
  | undecodable
  | readError

structure Member where
  path : String
  payload : Payload

inductive Archive
  | unreadable
  | readable (members : List Member)

structure Policy where
  version : String
  requiresPython : String
  licenses : List (String × List UInt8)

inductive Outcome
  | badZip
  | ambiguousMetadata
  | unreadableMetadata
  | undecodableMetadata
  | badHeader (field : String)
  | licenseDeclarations
  | missingLicense (name : String)
  | unreadableLicense (name : String)
  | wrongLicense (name : String)
  | accepted
  deriving DecidableEq, Repr

def normalizePython (value : String) : String :=
  let compact := String.ofList (value.toList.filter (· != ' '))
  String.intercalate "," ((compact.splitOn ",").mergeSort (· ≤ ·))

def crlfToLf : List UInt8 → List UInt8
  | 13 :: 10 :: rest => 10 :: crlfToLf rest
  | byte :: rest => byte :: crlfToLf rest
  | [] => []

def lfToCrlf (bytes : List UInt8) : List UInt8 :=
  bytes.flatMap (fun byte => if byte = 10 then [13, 10] else [byte])

private theorem crlfToLf_cons_noncr (byte : UInt8) (rest : List UInt8) (ordinary : byte ≠ 13) :
    crlfToLf (byte :: rest) = byte :: crlfToLf rest := by
  cases rest <;> simp [crlfToLf, ordinary]

theorem license_lf_crlf_agree (bytes : List UInt8) (noCR : (13 : UInt8) ∉ bytes) :
    crlfToLf (lfToCrlf bytes) = bytes ∧ crlfToLf bytes = bytes := by
  induction bytes with
  | nil => simp [lfToCrlf, crlfToLf]
  | cons byte rest ih =>
    have ordinary : byte ≠ 13 := fun h => noCR (by simp [h])
    have clean : (13 : UInt8) ∉ rest := fun h => noCR (List.mem_cons_of_mem _ h)
    have ⟨expanded, normalized⟩ := ih clean
    refine ⟨?_, by rw [crlfToLf_cons_noncr byte rest ordinary, normalized]⟩
    by_cases lineFeed : byte = 10
    · subst byte
      simp [lfToCrlf, crlfToLf] at expanded ⊢
      exact expanded
    · simp [lfToCrlf, lineFeed, crlfToLf_cons_noncr, ordinary, lfToCrlf] at expanded ⊢
      exact expanded

def metadataDirectory (policy : Policy) : String := "hoimin-" ++ policy.version ++ ".dist-info/"

def metadataPath (policy : Policy) : String := metadataDirectory policy ++ "METADATA"

def licensePath (policy : Policy) (name : String) : String := metadataDirectory policy ++ "licenses/" ++ name

def metadataPaths (members : List Member) : List String :=
  (members.map Member.path).filter (·.endsWith ".dist-info/METADATA")

def fieldValues (headers : List Header) (field : String) : List String :=
  headers.filterMap (fun (name, value) => if name.toLower == field.toLower then some value else none)

def commonHeaders (policy : Policy) : List Header := [
  ("Requires-Python", policy.requiresPython), ("License-Expression", "Elastic-2.0")
]

def requiredHeaders (policy : Policy) : List Header :=
  [("Name", "hoimin"), ("Version", policy.version)] ++ commonHeaders policy

def fieldMatches (headers : List Header) (required : Header) : Bool :=
  let actual := fieldValues headers required.1
  if required.1 == "Requires-Python" then
    actual.map normalizePython == [normalizePython required.2]
  else actual == [required.2]

def smokeCommonHeaders (policy : Policy) (headers : List Header) : Bool :=
  (commonHeaders policy).all (fieldMatches headers) && (fieldValues headers "Requires-Dist").isEmpty

def smokeMetadata (policy : Policy) (projectUrls : List String) : Archive → Bool
  | .unreadable => false
  | .readable members =>
    match members.filter (·.path.endsWith ".dist-info/METADATA") with
    | [⟨_, .metadata headers⟩] =>
      smokeCommonHeaders policy headers && fieldValues headers "Project-URL" == projectUrls
    | _ => false

def sameDeclarations (actual expected : List String) : Bool :=
  actual.all expected.contains && expected.all actual.contains

def checkLicenseContents (policy : Policy) (members : List Member) : List (String × List UInt8) → Outcome
  | [] => .accepted
  | (name, expected) :: rest =>
    match members.find? (fun m => m.path == licensePath policy name) with
    | some ⟨_, .bytes actual⟩ =>
      if crlfToLf actual == crlfToLf expected then checkLicenseContents policy members rest
      else .wrongLicense name
    | some ⟨_, .readError⟩ => .unreadableLicense name
    | _ => .missingLicense name

def checkHeaders (policy : Policy) (members : List Member) (headers : List Header) : Outcome :=
  match (requiredHeaders policy).find? (fun field => !fieldMatches headers field) with
  | some (field, _) => .badHeader field
  | none =>
    if fieldValues headers "Requires-Dist" ≠ [] then .badHeader "Requires-Dist"
    else if sameDeclarations (fieldValues headers "License-File") (policy.licenses.map Prod.fst) then
      checkLicenseContents policy members policy.licenses
    else .licenseDeclarations

def validate (policy : Policy) : Archive → Outcome
  | .unreadable => .badZip
  | .readable members =>
    if metadataPaths members = [metadataPath policy] ∧ (members.map Member.path).Nodup then
      match members.find? (fun m => m.path == metadataPath policy) with
      | some ⟨_, .metadata headers⟩ => checkHeaders policy members headers
      | some ⟨_, .readError⟩ => .unreadableMetadata
      | _ => .undecodableMetadata
    else .ambiguousMetadata

theorem accepted_wheel_has_unique_paths_and_metadata (policy : Policy) (members : List Member)
    (accepted : validate policy (.readable members) = .accepted) :
    metadataPaths members = [metadataPath policy] ∧ (members.map Member.path).Nodup := by
  simp only [validate] at accepted
  split at accepted
  · assumption
  · contradiction

theorem accepted_wheel_checks_every_required_header (policy : Policy) (members : List Member)
    (headers : List Header) (accepted : checkHeaders policy members headers = .accepted) :
    ∀ field ∈ requiredHeaders policy, fieldMatches headers field = true := by
  unfold checkHeaders at accepted
  split at accepted
  case h_1 => contradiction
  case h_2 noBadHeader =>
    intro field required
    have good := List.find?_eq_none.mp noBadHeader field required
    simpa using good

theorem accepted_headers_have_no_runtime_dependencies (policy : Policy) (members : List Member)
    (headers : List Header) (accepted : checkHeaders policy members headers = .accepted) :
    fieldValues headers "Requires-Dist" = [] := by
  unfold checkHeaders at accepted
  split at accepted
  · contradiction
  · split at accepted
    · contradiction
    · simpa using ‹¬ fieldValues headers "Requires-Dist" ≠ []›

theorem accepted_headers_pass_common_smoke_checks (policy : Policy) (members : List Member)
    (headers : List Header) (accepted : checkHeaders policy members headers = .accepted) :
    smokeCommonHeaders policy headers = true := by
  unfold smokeCommonHeaders
  rw [accepted_headers_have_no_runtime_dependencies policy members headers accepted]
  simp only [List.isEmpty_nil, Bool.and_true, List.all_eq_true]
  intro field shared
  exact accepted_wheel_checks_every_required_header policy members headers accepted
    field (List.mem_append_right _ shared)

theorem accepted_license_check_compares_each_body (policy : Policy) (members : List Member)
    (licenses : List (String × List UInt8))
    (accepted : checkLicenseContents policy members licenses = .accepted) :
    ∀ name expected, (name, expected) ∈ licenses →
      ∃ path actual, members.find? (fun m => m.path == licensePath policy name) = some ⟨path, .bytes actual⟩ ∧
        crlfToLf actual = crlfToLf expected := by
  induction licenses with
  | nil => simp
  | cons license rest ih =>
    obtain ⟨filename, contents⟩ := license
    simp only [checkLicenseContents] at accepted
    split at accepted
    case h_1 path actual found =>
      split at accepted
      case isTrue same =>
        intro name expected present
        rcases List.mem_cons.mp present with equal | inRest
        · cases equal
          exact ⟨path, actual, found, by simpa using same⟩
        · exact ih accepted name expected inRest
      case isFalse => contradiction
    case h_2 => contradiction
    case h_3 => contradiction

theorem scalar_field_acceptance_requires_exactly_one_value (headers : List Header) (field value : String)
    (ordinary : field ≠ "Requires-Python") (accepted : fieldMatches headers (field, value) = true) :
    fieldValues headers field = [value] := by
  simpa [fieldMatches, ordinary] using accepted

theorem python_field_acceptance_requires_one_normalized_value (headers : List Header) (expected : String)
    (accepted : fieldMatches headers ("Requires-Python", expected) = true) :
    ∃ actual, fieldValues headers "Requires-Python" = [actual] ∧
      normalizePython actual = normalizePython expected := by
  simp [fieldMatches] at accepted
  cases observed : fieldValues headers "Requires-Python" with
  | nil => simp [observed] at accepted
  | cons actual rest =>
    cases rest with
    | nil => exact ⟨actual, rfl, by simpa [observed] using accepted⟩
    | cons next rest => simp [observed] at accepted

theorem repeating_a_license_declaration_preserves_set_check (actual expected : List String)
    (license : String) (declared : license ∈ actual) :
    sameDeclarations (actual ++ [license]) expected = sameDeclarations actual expected := by
  have membership (name : String) : name ∈ actual ++ [license] ↔ name ∈ actual := by
    simp only [List.mem_append, List.mem_singleton]
    exact ⟨fun h => h.elim id (fun equal => equal ▸ declared), Or.inl⟩
  have lookup : (actual ++ [license]).contains = actual.contains := by
    funext name
    exact Bool.eq_iff_iff.mpr (by simpa only [List.contains_iff_mem] using membership name)
  simp only [sameDeclarations, lookup, List.all_append]
  apply Bool.eq_iff_iff.mpr
  simp only [Bool.and_eq_true, List.all_cons, List.all_nil, Bool.and_true]
  exact ⟨fun h => ⟨h.1.1, h.2⟩, fun h => ⟨⟨h.1, List.all_eq_true.mp h.1 license declared⟩, h.2⟩⟩

inductive BatchOutcome
  | badDigest (index : Nat)
  | badWheel (index : Nat) (reason : Outcome)
  | readyToStage
  deriving DecidableEq, Repr

/-- Input order is the sorted wheel filenames. Hash confirmation and metadata
validation are interleaved for each wheel. No staging begins on a prefix. -/
def validateBatch (policy : Policy) (index : Nat) : List (Bool × Archive) → BatchOutcome
  | [] => .readyToStage
  | (digestOK, wheel) :: rest =>
    if digestOK then
      match validate policy wheel with
      | .accepted => validateBatch policy (index + 1) rest
      | other => .badWheel index other
    else .badDigest index

theorem wheel_error_precedes_every_later_digest (policy : Policy) (index : Nat) (wheel : Archive)
    (later : List (Bool × Archive)) (reason : Outcome) (observed : validate policy wheel = reason)
    (failed : reason ≠ .accepted) :
    validateBatch policy index ((true, wheel) :: later) = .badWheel index reason := by
  cases reason <;> simp_all [validateBatch]

theorem stage_ready_requires_each_digest_and_wheel (policy : Policy) (index : Nat)
    (wheels : List (Bool × Archive)) (ready : validateBatch policy index wheels = .readyToStage) :
    ∀ wheel ∈ wheels, wheel.1 = true ∧ validate policy wheel.2 = .accepted := by
  induction wheels generalizing index with
  | nil => simp
  | cons current rest ih =>
    obtain ⟨digest, wheel⟩ := current
    cases digest with
    | false => simp [validateBatch] at ready
    | true =>
      cases valid : validate policy wheel <;> simp [validateBatch, valid] at ready
      intro entry member
      rcases List.mem_cons.mp member with rfl | present
      · trivial
      · exact ih (index + 1) ready entry present

private def startsWithMetadataField : List Char → Bool
  | [] => false
  | ':' :: _ => true
  | char :: rest => decide (33 ≤ char.toNat ∧ char.toNat ≤ 126) && startsWithMetadataField rest

/-- Physical header records match the envelope, continuation, and field-name grammar. -/
def metadataHeaderLine (line : String) : Bool :=
  line.startsWith "From " || (match line.toList with
    | ' ' :: _ | '\t' :: _ => true
    | chars => startsWithMetadataField chars)

structure HeaderState (α : Type) where
  archived : List α := []
  body : Bool := false

def retainMetadataLine (headerLine : α → Bool) (state : HeaderState α) (line : α) : HeaderState α :=
  if state.body then state
  else if headerLine line then { state with archived := line :: state.archived }
  else { state with body := true }

theorem state_body_is_sticky (headerLine : α → Bool) (lines : List α) (state : HeaderState α)
    (inBody : state.body = true) : lines.foldl (retainMetadataLine headerLine) state = state := by
  induction lines with
  | nil => rfl
  | cons line rest ih => simpa [retainMetadataLine, inBody] using ih

theorem header_bytes_agree_with_the_input_prefix (headerLine : α → Bool)
    (lines : List α) (state : HeaderState α) :
    (lines.foldl (retainMetadataLine headerLine) state).archived.reverse =
      state.archived.reverse ++ (if state.body then [] else lines.takeWhile headerLine) := by
  induction lines generalizing state with
  | nil => simp
  | cons line rest ih =>
    cases body : state.body
    · cases header : headerLine line
      · rw [List.foldl_cons]
        have frozen : (retainMetadataLine headerLine state line).body = true := by simp [retainMetadataLine, body, header]
        rw [state_body_is_sticky headerLine rest _ frozen]
        simp [retainMetadataLine, body, header]
      · rw [List.foldl_cons, ih]
        simp [retainMetadataLine, body, header, List.append_assoc]
    · rw [state_body_is_sticky headerLine _ state body]
      simp

theorem incrementally_parsing_lines_preserves_header_prefix (headerLine : α → Bool)
    (chunks : List (List α)) :
    let result := chunks.foldl (fun state lines => lines.foldl (retainMetadataLine headerLine) state) {}
    result.archived.reverse = chunks.flatten.takeWhile headerLine := by
  have flatten (state : HeaderState α) :
      chunks.foldl (fun input lines => lines.foldl (retainMetadataLine headerLine) input) state =
        chunks.flatten.foldl (retainMetadataLine headerLine) state := by
    induction chunks generalizing state with
    | nil => rfl
    | cons first rest ih => rw [List.foldl_cons, List.flatten_cons, List.foldl_append, ih]
  dsimp only
  rw [flatten, header_bytes_agree_with_the_input_prefix]
  rfl

inductive MetadataRead
  | crcError
  | invalidUtf8
  | headers (lines : List String)
  deriving DecidableEq, Repr

def readMetadata (chunks : List (List String)) (crcOk utf8Ok : Bool) : MetadataRead :=
  if !crcOk then .crcError
  else if !utf8Ok then .invalidUtf8
  else
    let result := chunks.foldl (fun state lines => lines.foldl (retainMetadataLine metadataHeaderLine) state) {}
    .headers result.archived.reverse

theorem returned_metadata_requires_valid_wire_and_exact_header_prefix
    (chunks : List (List String)) (crcOk utf8Ok : Bool) (lines : List String) :
    readMetadata chunks crcOk utf8Ok = .headers lines ↔
      crcOk = true ∧ utf8Ok = true ∧ lines = chunks.flatten.takeWhile metadataHeaderLine := by
  cases crcOk <;> cases utf8Ok <;>
    simp [readMetadata, incrementally_parsing_lines_preserves_header_prefix, eq_comm]

theorem metadata_crc_error_takes_precedence (chunks : List (List String)) (utf8Ok : Bool) :
    readMetadata chunks false utf8Ok = .crcError := rfl

structure LicenseNormalizer where
  pendingCr : Bool := false
  reversed : List UInt8 := []

def feedLicense (state : LicenseNormalizer) (byte : UInt8) : LicenseNormalizer :=
  if state.pendingCr then
    if byte = 10 then ⟨false, 10 :: state.reversed⟩
    else if byte = 13 then ⟨true, 13 :: state.reversed⟩
    else ⟨false, byte :: 13 :: state.reversed⟩
  else if byte = 13 then ⟨true, state.reversed⟩
  else ⟨false, byte :: state.reversed⟩

def finishLicense (state : LicenseNormalizer) : List UInt8 :=
  state.reversed.reverse ++ (if state.pendingCr then [13] else [])

theorem normalizes_remaining_input (bytes : List UInt8) (initial : LicenseNormalizer) :
    finishLicense (bytes.foldl feedLicense initial) =
      initial.reversed.reverse ++ crlfToLf (if initial.pendingCr then 13 :: bytes else bytes) := by
  induction bytes generalizing initial with
  | nil => cases marker : initial.pendingCr <;> simp [finishLicense, marker, crlfToLf]
  | cons byte rest ih =>
    rw [List.foldl_cons, ih]
    cases marker : initial.pendingCr
    · by_cases cr : byte = 13
      · subst byte
        simp [feedLicense, marker]
      · simp [feedLicense, marker, cr, crlfToLf_cons_noncr, List.append_assoc]
    · by_cases cr : byte = 13
      · subst byte
        simp [feedLicense, marker, crlfToLf, List.append_assoc]
      · by_cases lf : byte = 10
        · subst byte
          simp [feedLicense, marker, crlfToLf, List.append_assoc]
        · simp [feedLicense, marker, cr, lf, crlfToLf, crlfToLf_cons_noncr, List.append_assoc]

theorem normalization_is_independent_of_chunk_boundaries (chunks : List (List UInt8)) :
    finishLicense (chunks.foldl (fun state bytes => bytes.foldl feedLicense state) {}) = crlfToLf chunks.flatten := by
  have flatten (state : LicenseNormalizer) :
      chunks.foldl (fun cursor bytes => bytes.foldl feedLicense cursor) state = chunks.flatten.foldl feedLicense state := by
    induction chunks generalizing state with
    | nil => rfl
    | cons first rest ih => rw [List.foldl_cons, List.flatten_cons, List.foldl_append, ih]
  rw [flatten, normalizes_remaining_input]
  rfl

theorem pending_cr_is_the_last_input_byte (bytes : List UInt8) (initial : LicenseNormalizer) :
    (bytes.foldl feedLicense initial).pendingCr =
      (bytes.getLast?.map (fun byte => decide (byte = 13))).getD initial.pendingCr := by
  induction bytes generalizing initial with
  | nil => rfl
  | cons byte tail ih =>
    rw [List.foldl_cons, ih]
    cases tail with
    | nil =>
      simp only [List.getLast?_nil, Option.map_none, Option.getD_none, List.getLast?_singleton,
        Option.map_some, Option.getD_some]
      cases state : initial.pendingCr
      · by_cases cr : byte = 13 <;> simp [feedLicense, state, cr]
      · by_cases cr : byte = 13
        · subst byte
          simp [feedLicense, state]
        · by_cases lf : byte = 10 <;> simp [feedLicense, state, cr, lf]
    | cons first remaining =>
      rw [List.getLast?_eq_some_getLast (l := first :: remaining) (by simp)]
      rfl

def feedLicenseChunk (state : LicenseNormalizer) (chunk : List UInt8) : LicenseNormalizer :=
  let wire := if state.pendingCr then 13 :: chunk else chunk
  let pending := decide (wire.getLast? = some 13)
  let ready := if pending then wire.dropLast else wire
  ⟨pending, (crlfToLf ready).reverse ++ state.reversed⟩

private theorem normalizes_append_cr (bytes : List UInt8) :
    crlfToLf (bytes ++ [13]) = crlfToLf bytes ++ [13] := by
  let state := bytes.foldl feedLicense {}
  have original : finishLicense state = crlfToLf bytes := normalizes_remaining_input bytes {}
  have added : finishLicense (feedLicense state 13) = crlfToLf (bytes ++ [13]) := by
    have whole := normalizes_remaining_input (bytes ++ [13]) {}
    rw [List.foldl_append, List.foldl_cons, List.foldl_nil] at whole
    exact whole
  rw [← original, ← added]
  cases marker : state.pendingCr <;>
    simp [feedLicense, finishLicense, marker, List.append_assoc]

private theorem chunk_finish (state : LicenseNormalizer) (chunk : List UInt8) :
    finishLicense (feedLicenseChunk state chunk) =
      state.reversed.reverse ++ crlfToLf (if state.pendingCr then 13 :: chunk else chunk) := by
  let wire := if state.pendingCr then 13 :: chunk else chunk
  change finishLicense ⟨decide (wire.getLast? = some 13),
    (crlfToLf (if decide (wire.getLast? = some 13) then wire.dropLast else wire)).reverse ++ state.reversed⟩ =
    state.reversed.reverse ++ crlfToLf wire
  by_cases pending : wire.getLast? = some 13
  · obtain ⟨before, atEnd⟩ := List.getLast?_eq_some_iff.mp pending
    have normal : crlfToLf wire = crlfToLf wire.dropLast ++ [13] := by
      simp [atEnd, normalizes_append_cr]
    simp [finishLicense, pending, normal, List.append_assoc]
  · simp [finishLicense, pending]

private theorem chunk_pending (state : LicenseNormalizer) (chunk : List UInt8) :
    (feedLicenseChunk state chunk).pendingCr = (chunk.foldl feedLicense state).pendingCr := by
  rw [pending_cr_is_the_last_input_byte]
  cases chunk with
  | nil => cases p : state.pendingCr <;> simp [feedLicenseChunk, p]
  | cons b bs => cases p : state.pendingCr <;> simp [feedLicenseChunk, p, List.getLast?_cons]

private theorem license_normalization_state_eq (left right : LicenseNormalizer)
    (pending : left.pendingCr = right.pendingCr) (finished : finishLicense left = finishLicense right) :
    left = right := by
  rcases left with ⟨p, l⟩
  rcases right with ⟨q, r⟩
  dsimp at pending
  subst q
  have contents : l = r := List.reverse_inj.mp (List.append_cancel_right finished)
  subst r
  rfl

theorem license_chunk_normalization_matches_bytewise (state : LicenseNormalizer) (chunk : List UInt8) :
    feedLicenseChunk state chunk = chunk.foldl feedLicense state := by
  apply license_normalization_state_eq _ _ (chunk_pending state chunk)
  rw [chunk_finish, normalizes_remaining_input]

private theorem license_chunks_agree_with_whole_input (chunks : List (List UInt8)) :
    finishLicense (chunks.foldl feedLicenseChunk {}) = crlfToLf chunks.flatten := by
  have sameStep : feedLicenseChunk = fun state bytes => bytes.foldl feedLicense state :=
    funext fun state => funext fun bytes => license_chunk_normalization_matches_bytewise state bytes
  rw [sameStep, normalization_is_independent_of_chunk_boundaries]

inductive LicenseRead
  | badCrc
  | different
  | matched
  deriving DecidableEq, Repr

def readLicense (chunks : List (List UInt8)) (reference : List UInt8) (crcValid : Bool) :
    LicenseRead :=
  if !crcValid then .badCrc
  else
    let state := chunks.foldl feedLicenseChunk {}
    if finishLicense state = crlfToLf reference then .matched else .different

theorem license_match_requires_valid_crc_and_normalized_equality
    (chunks : List (List UInt8)) (reference : List UInt8) (crcValid : Bool) :
    readLicense chunks reference crcValid = .matched ↔
      crcValid = true ∧ crlfToLf chunks.flatten = crlfToLf reference := by
  cases crcValid <;> simp [readLicense, license_chunks_agree_with_whole_input]

theorem license_crc_error_takes_precedence (chunks : List (List UInt8)) (reference : List UInt8) :
    readLicense chunks reference false = .badCrc := rfl

end ReleaseOracle.WheelValidation
