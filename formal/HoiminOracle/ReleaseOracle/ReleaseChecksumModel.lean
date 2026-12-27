/- The GitHub Release verifier consumes the canonical manifest for a validated
asset inventory. PyPI preparation parses every row, then checks the wheel
projection against its separately downloaded wheels. Digests are inputs. -/
namespace ReleaseOracle.ReleaseChecksum

structure Entry where
  name : String
  digest : String
  deriving DecidableEq, Repr

def lowerHex (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f')

def nameChar (c : Char) : Bool :=
  c.isDigit || ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || c ∈ ['_', '.', '-']

/-- The Python text reader combines CRLF. `str.splitlines()` recognizes the
additional separators and consumes a terminal separator without a final row. -/
def lineBreak (c : Char) : Bool :=
  c ∈ ['\n', '\r', '\x0b', '\x0c', '\x1c', '\x1d', '\x1e', '\u0085', '\u2028', '\u2029']

def splitRows : List Char → List Char → Bool → List (List Char)
  | [], reversed, _ => if reversed.isEmpty then [] else [reversed.reverse]
  | c :: rest, reversed, afterCR =>
    if afterCR && c == '\n' then splitRows rest [] false
    else if lineBreak c then reversed.reverse :: splitRows rest [] (c == '\r')
    else splitRows rest (c :: reversed) false

def validDigest (chars : List Char) : Bool := chars.length == 64 && chars.all lowerHex

def validName (chars : List Char) : Bool := !chars.isEmpty && chars.all nameChar

def wellFormed (entry : Entry) : Bool := validDigest entry.digest.toList && validName entry.name.toList

def parseRow (row : List Char) : Option Entry :=
  let digest := row.take 64
  match row.drop 64 with
  | ' ' :: ' ' :: name =>
    if validDigest digest && validName name then some ⟨String.ofList name, String.ofList digest⟩ else none
  | _ => none

def names (rows : List Entry) : List String := rows.map Entry.name

def parse (input : String) : Option (List Entry) := do
  let rows ← (splitRows input.toList [] false).mapM parseRow
  if (names rows).Nodup then some rows else none

def wheelRows (rows : List Entry) : List Entry := rows.filter (·.name.endsWith ".whl")

def renderRow (entry : Entry) : List Char := entry.digest.toList ++ [' ', ' '] ++ entry.name.toList

def order (rows : List Entry) : List Entry := rows.mergeSort (fun l r => l.name ≤ r.name)

def renderWith (ending : List Char) (rows : List Entry) : String :=
  String.ofList (rows.flatMap (fun row => renderRow row ++ ending))

def render (rows : List Entry) : String := renderWith ['\n'] rows

inductive Input | absent | undecodable | text (contents : String)
  deriving DecidableEq, Repr

def verifyGitHub (assets : List Entry) (input : Input) : Bool :=
  input == .text (render (order assets))

inductive PyPIResult | absent | undecodable | invalidRows | wrongInventory | wrongDigest | accepted
  deriving DecidableEq, Repr

def sameNames (left right : List Entry) : Bool :=
  (names left).all (names right).contains && (names right).all (names left).contains

def verifyWheels (listed measured : List Entry) : PyPIResult :=
  if !sameNames listed measured then .wrongInventory
  else if measured.all listed.contains then .accepted else .wrongDigest

def verifyPyPI (measured : List Entry) : Input → PyPIResult
  | .absent => .absent
  | .undecodable => .undecodable
  | .text contents =>
    match parse contents with
    | none => .invalidRows
    | some rows => verifyWheels (wheelRows rows) measured

theorem github_accepts_exact_rendering (assets : List Entry) (input : Input)
    (accepted : verifyGitHub assets input = true) : input = .text (render (order assets)) := by
  simpa [verifyGitHub] using accepted

theorem parse_has_unique_names (input : String) (rows : List Entry) (parsed : parse input = some rows) :
    (names rows).Nodup := by
  unfold parse at parsed
  cases decoded : (splitRows input.toList [] false).mapM parseRow with
  | none => simp [decoded] at parsed
  | some listed =>
    by_cases unique : (names listed).Nodup
    · simp [decoded, unique] at parsed
      simpa [← parsed] using unique
    · simp [decoded, unique] at parsed

theorem accepted_pypi_verifies_each_wheel (contents : String) (measured : List Entry)
    (accepted : verifyPyPI measured (.text contents) = .accepted) :
    ∃ rows, parse contents = some rows ∧ (names rows).Nodup ∧
      sameNames (wheelRows rows) measured = true ∧ ∀ entry ∈ measured, entry ∈ wheelRows rows := by
  cases parsed : parse contents with
  | none => simp [verifyPyPI, parsed] at accepted
  | some rows =>
    have unique := parse_has_unique_names contents rows parsed
    have inventory : sameNames (wheelRows rows) measured = true := by
      by_cases equalNames : sameNames (wheelRows rows) measured
      · exact equalNames
      · simp [verifyPyPI, parsed, verifyWheels, equalNames] at accepted
    refine ⟨rows, rfl, unique, inventory, ?_⟩
    have digests : measured.all (wheelRows rows).contains = true := by
      by_cases equalDigests : measured.all (wheelRows rows).contains
      · exact equalDigests
      · simp [verifyPyPI, parsed, verifyWheels, inventory, equalDigests] at accepted
    intro entry member
    simpa using List.all_eq_true.mp digests entry member

private theorem verify_wheels_permutation (left right measured : List Entry) (same : left.Perm right) :
    verifyWheels left measured = verifyWheels right measured := by
  have keyed : (names left).Perm (names right) := same.map Entry.name
  have inventory : (names left).all (names measured).contains = (names right).all (names measured).contains := by
    apply Bool.eq_iff_iff.mpr
    simp only [List.all_eq_true]
    exact ⟨fun h name member => h name (keyed.mem_iff.mpr member),
      fun h name member => h name (keyed.mem_iff.mp member)⟩
  have sameNamesLookup : (names left).contains = (names right).contains := by
    funext name
    exact Bool.eq_iff_iff.mpr (by simpa only [List.contains_iff_mem] using
      (keyed.mem_iff : name ∈ names left ↔ name ∈ names right))
  have sameDigestLookup : left.contains = right.contains := by
    funext entry
    exact Bool.eq_iff_iff.mpr (by simpa only [List.contains_iff_mem] using
      (same.mem_iff : entry ∈ left ↔ entry ∈ right))
  simp only [verifyWheels, sameNames, inventory, sameNamesLookup, sameDigestLookup] <;> rfl

theorem pypi_depends_on_wheel_projection (left right : String) (leftRows rightRows measured : List Entry)
    (leftParsed : parse left = some leftRows) (rightParsed : parse right = some rightRows)
    (wheels : (wheelRows leftRows).Perm (wheelRows rightRows)) :
    verifyPyPI measured (.text left) = verifyPyPI measured (.text right) := by
  simp only [verifyPyPI, leftParsed, rightParsed]
  exact verify_wheels_permutation _ _ _ wheels

theorem parse_rendered_row (entry : Entry) (valid : wellFormed entry = true) :
    parseRow (renderRow entry) = some entry := by
  cases entry with
  | mk name digest =>
    have length : digest.toList.length = 64 := by
      simp [wellFormed, validDigest] at valid
      exact valid.1.1
    have validParts : (validDigest digest.toList && validName name.toList) = true := valid
    simp [parseRow, renderRow, List.append_assoc, ← length, validParts]

theorem parsed_row_is_exact (row : List Char) (entry : Entry) (parsed : parseRow row = some entry) :
    wellFormed entry = true ∧ renderRow entry = row := by
  unfold parseRow at parsed
  dsimp at parsed
  split at parsed
  · rename_i filename cut
    by_cases valid : validDigest (row.take 64) && validName filename
    · simp [valid] at parsed
      subst entry
      constructor
      · simpa [wellFormed] using valid
      · simp [renderRow, List.append_assoc, ← cut, List.take_append_drop]
    · simp [valid] at parsed
  · contradiction

private theorem separator_cannot_appear_in_field (c : Char) (separator : lineBreak c = true) :
    lowerHex c = false ∧ nameChar c = false := by
  simp [lineBreak] at separator
  rcases separator with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide

private theorem rendered_row_has_no_separator (entry : Entry) (valid : wellFormed entry = true)
    (c : Char) (present : c ∈ renderRow entry) : lineBreak c = false := by
  have fields := Bool.and_eq_true_iff.mp valid
  have decoded := Bool.and_eq_true_iff.mp fields.1
  have safeName := Bool.and_eq_true_iff.mp fields.2
  by_cases separator : lineBreak c
  · have excluded := separator_cannot_appear_in_field c separator
    rw [renderRow, List.mem_append, List.mem_append] at present
    rcases present with (digest | spaces) | name
    · exact False.elim (Bool.noConfusion (excluded.1.symm.trans (List.all_eq_true.mp decoded.2 c digest)))
    · simp at spaces
      subst c
      contradiction
    · exact False.elim (Bool.noConfusion (excluded.2.symm.trans (List.all_eq_true.mp safeName.2 c name)))
  · simpa using separator

private theorem split_before_boundary (row suffix reversed : List Char)
    (clean : ∀ c ∈ row, lineBreak c = false) :
    splitRows (row ++ suffix) reversed false =
      splitRows suffix (row.reverse ++ reversed) false := by
  induction row generalizing reversed with
  | nil => simp
  | cons c rest ih =>
    have headClean := clean c (by simp)
    have tailClean character (present : character ∈ rest) := clean character (by simp [present])
    simp [splitRows, headClean, ih (c :: reversed) tailClean, List.append_assoc]

private theorem split_rendered (ending : List Char) (rows : List Entry)
    (valid : ∀ row ∈ rows, wellFormed row = true)
    (delimiter : ∀ suffix reversed, splitRows (ending ++ suffix) reversed false =
      reversed.reverse :: splitRows suffix [] false) :
    splitRows (renderWith ending rows).toList [] false = rows.map renderRow := by
  induction rows with
  | nil => simp [renderWith, splitRows]
  | cons current rest ih =>
    have headValid := valid current (by simp)
    have tailValid row (present : row ∈ rest) := valid row (by simp [present])
    have clean := rendered_row_has_no_separator current headValid
    simpa [renderWith, List.append_assoc, split_before_boundary _ _ _ clean, delimiter] using ih tailValid

private theorem split_lf (rows : List Entry) (valid : ∀ row ∈ rows, wellFormed row = true) :
    splitRows (render rows).toList [] false = rows.map renderRow :=
  split_rendered ['\n'] rows valid (by intro suffix reversed; simp [splitRows, lineBreak])

theorem crlf_and_lf_parse_identically (rows : List Entry) (valid : ∀ row ∈ rows, wellFormed row = true) :
    parse (renderWith ['\r', '\n'] rows) = parse (render rows) := by
  have crlf := split_rendered ['\r', '\n'] rows valid (by intro suffix reversed; simp [splitRows, lineBreak])
  simp only [parse, crlf, split_lf rows valid]

private theorem read_rendered (rows : List Entry) (valid : ∀ row ∈ rows, wellFormed row = true) :
    (rows.map renderRow).mapM parseRow = some rows := by
  induction rows with
  | nil => rfl
  | cons row rest ih =>
    have headValid := valid row (by simp)
    have tailValid entry (present : entry ∈ rest) := valid entry (by simp [present])
    simp [List.mapM_cons, parse_rendered_row row headValid, ih tailValid]

theorem canonical_manifest_parses (rows : List Entry) (valid : ∀ row ∈ rows, wellFormed row = true)
    (unique : (names rows).Nodup) : parse (render rows) = some rows := by
  simp [parse, split_lf rows valid, read_rendered rows valid, unique]

theorem canonical_manifest_matches_both_verifiers (assets : List Entry)
    (valid : ∀ entry ∈ assets, wellFormed entry = true) (unique : (names assets).Nodup) :
    let canonical := .text (render (order assets))
    verifyGitHub assets canonical = true ∧ verifyPyPI (wheelRows assets) canonical = .accepted := by
  have permutation : (order assets).Perm assets := List.mergeSort_perm _ _
  have validOrdered row (member : row ∈ order assets) := valid row (permutation.mem_iff.mp member)
  have uniqueOrdered : (names (order assets)).Nodup := (permutation.map Entry.name).nodup_iff.mpr unique
  have parsed := canonical_manifest_parses (order assets) validOrdered uniqueOrdered
  have projected : (wheelRows (order assets)).Perm (wheelRows assets) := by
    unfold wheelRows
    exact permutation.filter (fun (entry : Entry) => entry.name.endsWith ".whl")
  have agreement := verify_wheels_permutation _ _ (wheelRows assets) projected
  constructor
  · simp [verifyGitHub]
  · simp only [verifyPyPI, parsed, agreement]
    simp [verifyWheels, sameNames, List.all_eq_true]

structure ScanState where
  rowsReversed : List (List Char) := []
  lineReversed : List Char := []
  afterCr : Bool := false

def scanManifestCharacter (state : ScanState) (char : Char) : ScanState :=
  if state.afterCr && char == '\n' then { state with lineReversed := [], afterCr := false }
  else if lineBreak char then ⟨state.lineReversed.reverse :: state.rowsReversed, [], char == '\r'⟩
  else { state with lineReversed := char :: state.lineReversed, afterCr := false }

def linesAtEof (state : ScanState) : List (List Char) :=
  state.rowsReversed.reverse ++ (if state.lineReversed.isEmpty then [] else [state.lineReversed.reverse])

theorem consume_matches_splitRows (data : List Char) (initial : ScanState) :
    linesAtEof (data.foldl scanManifestCharacter initial) =
      initial.rowsReversed.reverse ++ splitRows data initial.lineReversed initial.afterCr := by
  induction data generalizing initial with
  | nil => simp [linesAtEof, splitRows]
  | cons char rest ih =>
    rw [List.foldl_cons, ih]
    by_cases joined : initial.afterCr && char == '\n'
    · simp [scanManifestCharacter, splitRows, joined]
    · by_cases boundary : lineBreak char
      · simp [scanManifestCharacter, splitRows, joined, boundary, List.append_assoc]
      · simp [scanManifestCharacter, splitRows, joined, boundary]

theorem manifest_chunks_preserve_rows (chunks : List (List Char)) :
    linesAtEof (chunks.foldl (fun state chunk => chunk.foldl scanManifestCharacter state) {}) =
      splitRows chunks.flatten [] false := by
  have flatten (state : ScanState) :
      chunks.foldl (fun cursor chunk => chunk.foldl scanManifestCharacter cursor) state =
        chunks.flatten.foldl scanManifestCharacter state := by
    induction chunks generalizing state with
    | nil => rfl
    | cons first rest ih => rw [List.foldl_cons, List.flatten_cons, List.foldl_append, ih]
  rw [flatten, consume_matches_splitRows]
  rfl

def collectWheels (seen : List String) : List (List Char) → Option (List Entry)
  | [] => some []
  | line :: rest => do
    let row ← parseRow line
    if row.name ∈ seen then none
    else
      let tail ← collectWheels (row.name :: seen) rest
      return if row.name.endsWith ".whl" then row :: tail else tail

private theorem fits_existing_names (row : Entry) (rows : List Entry) (seen : List String) :
    (∀ name ∈ names rows, name ∉ row.name :: seen) ↔
      row.name ∉ names rows ∧ ∀ name ∈ names rows, name ∉ seen := by
  constructor
  · intro unique
    refine ⟨fun present => unique row.name present (by simp), ?_⟩
    exact fun name present earlier => unique name present (by simp [earlier])
  · rintro ⟨noHead, noEarlier⟩ name present duplicated
    rcases List.mem_cons.mp duplicated with rfl | earlier
    · exact noHead present
    · exact noEarlier name present earlier

private def admissibleNames (seen : List String) (rows : List Entry) : Prop :=
  (names rows).Nodup ∧ ∀ name ∈ names rows, name ∉ seen

private theorem admissible_cons (seen : List String) (row : Entry) (rows : List Entry) :
    admissibleNames seen (row :: rows) ↔
      row.name ∉ seen ∧ admissibleNames (row.name :: seen) rows := by
  have fresh := fits_existing_names row rows seen
  change (row.name :: names rows).Nodup ∧ (∀ name ∈ row.name :: names rows, name ∉ seen) ↔
    row.name ∉ seen ∧ ((names rows).Nodup ∧ (∀ name ∈ names rows, name ∉ row.name :: seen))
  rw [List.nodup_cons, List.forall_mem_cons, fresh]
  simp only [and_comm, and_left_comm, and_assoc]

open Classical in
theorem collected_wheels_are_the_exact_projection (lines : List (List Char)) (seen : List String) :
    collectWheels seen lines = (do
      let rows ← lines.mapM parseRow
      if admissibleNames seen rows then some (wheelRows rows) else none) := by
  induction lines generalizing seen with
  | nil => simp [collectWheels, names, wheelRows, admissibleNames]
  | cons line rest ih =>
    cases head : parseRow line with
    | none => simp [collectWheels, head]
    | some row =>
      cases tail : rest.mapM parseRow with
      | none => simp [collectWheels, head, ih, tail]
      | some listed =>
        by_cases duplicate : row.name ∈ seen
        · simp [collectWheels, head, tail, duplicate, admissible_cons]
        · by_cases valid : admissibleNames (row.name :: seen) listed <;>
            simp [collectWheels, head, tail, duplicate, ih, admissible_cons, valid, wheelRows]
          rw [List.filter_cons]

theorem streaming_manifest_exact_wheel_projection (chunks : List (List Char)) :
    collectWheels [] (linesAtEof (chunks.foldl (fun state chunk => chunk.foldl scanManifestCharacter state) {}))
      = (parse (String.ofList chunks.flatten)).map wheelRows := by
  rw [manifest_chunks_preserve_rows, collected_wheels_are_the_exact_projection]
  simp only [parse, String.toList_ofList]
  cases parsed : (splitRows chunks.flatten [] false).mapM parseRow with
  | none => simp
  | some rows =>
    by_cases unique : (names rows).Nodup <;> simp [unique, admissibleNames]

inductive ManifestScanResult
  | wrongDigest
  | invalidUtf8
  | invalidRows
  | wheelChecksums (rows : List Entry)
  deriving DecidableEq, Repr

def scanManifest (chunks : List (List Char)) (digestValid utf8Valid : Bool) : ManifestScanResult :=
  if !digestValid then .wrongDigest
  else if !utf8Valid then .invalidUtf8
  else
    let rows := linesAtEof (chunks.foldl (fun state chunk => chunk.foldl scanManifestCharacter state) {})
    match collectWheels [] rows with
    | none => .invalidRows
    | some wheels => .wheelChecksums wheels

theorem scan_manifest_matches_whole_text_and_error_precedence
    (chunks : List (List Char)) (digestValid utf8Valid : Bool) :
    scanManifest chunks digestValid utf8Valid =
      if !digestValid then .wrongDigest
      else if !utf8Valid then .invalidUtf8
      else
        match parse (String.ofList chunks.flatten) with
        | none => .invalidRows
        | some rows => .wheelChecksums (wheelRows rows) := by
  cases digestValid <;> cases utf8Valid <;>
    simp [scanManifest, streaming_manifest_exact_wheel_projection]
  cases parse (String.ofList chunks.flatten) <;> rfl

end ReleaseOracle.ReleaseChecksum
