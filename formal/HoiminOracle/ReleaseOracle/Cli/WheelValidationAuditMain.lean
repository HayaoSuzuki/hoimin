import ReleaseOracle.WheelValidationModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.WheelValidationAuditMain

open ReleaseOracle.WheelValidation

private def noticeNames := ["LICENSE", "vendor/ruff_python_parser/LICENSE", "licenses/zstandard.txt"]

private def referenceNotice : List UInt8 := [65, 10, 66, 10]

private def policy : Policy := ⟨"1.2.3", ">=3.14,<3.16", noticeNames.map (·, referenceNotice)⟩

private def projectUrls : List String := [
  "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
  "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
  "Repository, https://github.com/HayaoSuzuki/hoimin"
]

private inductive Style | lf | crlf | bareCr | modified

private def Style.contents : Style → List UInt8
  | .lf => referenceNotice
  | .crlf => lfToCrlf referenceNotice
  | .bareCr => referenceNotice.map (fun byte => if byte = 10 then 13 else byte)
  | .modified => [67]

private def Style.label : Style → String
  | .lf => "lf"
  | .crlf => "crlf"
  | .bareCr => "cr"
  | .modified => "modified"

private inductive Content
  | headers (headers : List Header)
  | invalidUtf8
  | readError
  | license (name : String) (style : Style)
  | other

private structure Entry where
  path : String
  content : Content

private structure Wheel where
  entries : Option (List Entry)
  digestOK : Bool := true

private def metadata : List Header :=
  ("Metadata-Version", "2.4") :: requiredHeaders policy ++ noticeNames.map ("License-File", ·) ++
    projectUrls.map ("Project-URL", ·)

private def regular : List Entry :=
  ⟨metadataPath policy, .headers metadata⟩ :: noticeNames.map (fun name => ⟨licensePath policy name, .license name .lf⟩)

private def good : Wheel := ⟨some regular, true⟩

private def withHeaders (headers : List Header) : Wheel :=
  ⟨some (⟨metadataPath policy, .headers headers⟩ :: regular.drop 1), true⟩

private def replaceHeader (field value : String) : Wheel :=
  withHeaders (metadata.map (fun original => if original.1 == field then (field, value) else original))

private def replaceNotice (name : String) (style : Style) : Wheel :=
  ⟨some (regular.map (fun entry => if entry.path == licensePath policy name then
    { entry with content := .license name style } else entry)), true⟩

private def badName : Wheel := withHeaders (("Name", "hoimin") :: metadata)
private def badZip : Wheel := ⟨none, true⟩
private def badDigest : Wheel := { good with digestOK := false }

private structure Fixture where
  id : String
  wheels : List Wheel

private def single (id : String) (wheel : Wheel) : Fixture := ⟨id, [wheel, good, good]⟩

private def fixtures : List Fixture := [
  single "canonical" good,
  single "unreadable_zip" badZip,
  single "missing_metadata" ⟨some (regular.drop 1), true⟩,
  single "metadata_wrong_version_path" ⟨some (⟨"hoimin-1.2.4.dist-info/METADATA", .headers metadata⟩ :: regular.drop 1), true⟩,
  single "second_metadata_path" ⟨some (regular ++ [⟨"other.dist-info/METADATA", .headers metadata⟩]), true⟩,
  single "duplicate_archive_member" ⟨some (regular ++ [⟨"notice.txt", .other⟩, ⟨"notice.txt", .other⟩]), true⟩,
  single "extra_archive_member" ⟨some (regular ++ [⟨"notice.txt", .other⟩]), true⟩,
  single "undecodable_metadata" ⟨some (⟨metadataPath policy, .invalidUtf8⟩ :: regular.drop 1), true⟩,
  single "metadata_crc_read_failure" ⟨some (⟨metadataPath policy, .readError⟩ :: regular.drop 1), true⟩,
  single "repeated_name" badName,
  single "case_insensitive_headers" (withHeaders (metadata.map fun (name, value) => (name.toLower, value))),
  single "version_before_python" (withHeaders (metadata.map fun header =>
    if header.1 == "Version" then (header.1, "1.2.4")
    else if header.1 == "Requires-Python" then (header.1, ">=2") else header)),
  single "reordered_python_specifiers" (replaceHeader "Requires-Python" "<3.16, >=3.14"),
  single "tab_in_python_specifiers" (replaceHeader "Requires-Python" ">=3.14,\t<3.16"),
  single "repeated_python_specifier" (replaceHeader "Requires-Python" ">=3.14,>=3.14,<3.16"),
  single "duplicate_python_header" (withHeaders (metadata ++ [("Requires-Python", "<3.16, >=3.14")])),
  single "missing_python_header" (withHeaders (metadata.filter (·.1 != "Requires-Python"))),
  single "wrong_license_expression" (replaceHeader "License-Expression" "MIT"),
  single "duplicate_license_expression" (withHeaders (metadata ++ [("license-expression", "MIT")])),
  single "missing_license_expression" (withHeaders (metadata.filter (·.1 != "License-Expression"))),
  single "runtime_dependency" (withHeaders (metadata ++ [("Requires-Dist", "pytest")])),
  single "empty_runtime_dependency" (withHeaders (metadata ++ [("requires-dist", "")])),
  single "dependency_failure_precedes_bad_license"
    (withHeaders ((metadata.filter (· != ("License-File", "LICENSE"))) ++ [("Requires-Dist", "pytest")])),
  single "duplicate_license_declaration" (withHeaders (("license-file", "LICENSE") :: metadata)),
  single "extra_license_declaration" (withHeaders (("License-File", "README.md") :: metadata)),
  single "missing_license_declaration" (withHeaders (metadata.filter (· != ("License-File", "LICENSE")))),
  single "missing_license_body" ⟨some (regular.filter (·.path != licensePath policy "LICENSE")), true⟩,
  single "crlf_license" (replaceNotice "LICENSE" .crlf),
  single "bare_cr_license" (replaceNotice "LICENSE" .bareCr),
  single "changed_later_license" (replaceNotice "licenses/zstandard.txt" .modified),
  single "license_crc_read_failure" ⟨some (regular.map (fun entry =>
    if entry.path == licensePath policy "LICENSE" then { entry with content := .readError } else entry)), true⟩,
  ⟨"metadata_failure_precedes_later_digest", [good, badName, badDigest]⟩,
  ⟨"earlier_digest_precedes_later_metadata", [good, badDigest, badName]⟩,
  single "digest_precedes_own_zip" ({ badZip with digestOK := false })
]

private def Entry.toMember (entry : Entry) : Member :=
  ⟨entry.path, match entry.content with
    | .headers headers => .metadata headers
    | .license _ style => .bytes style.contents
    | .invalidUtf8 => .undecodable
    | .readError => .readError
    | .other => .bytes [79]⟩

private def Wheel.encode (wheel : Wheel) : Bool × Archive :=
  ⟨wheel.digestOK, match wheel.entries with
    | none => .unreadable
    | some entries => .readable (entries.map Entry.toMember)⟩

private def Entry.json (entry : Entry) : Lean.Json := Lean.Json.mkObj [
  ("path", .str entry.path), ("payload", Lean.Json.mkObj (match entry.content with
    | .headers headers => [("kind", .str "headers"), ("headers", Lean.toJson headers)]
    | .invalidUtf8 => [("kind", .str "undecodable")]
    | .readError => [("kind", .str "read_error")]
    | .license name style => [("kind", .str "license"), ("name", .str name), ("style", .str style.label)]
    | .other => [("kind", .str "other")]))]

private def Wheel.json (wheel : Wheel) : Lean.Json := Lean.Json.mkObj [
  ("digest_ok", Lean.toJson wheel.digestOK),
  ("smoke_ok", Lean.toJson (smokeMetadata policy projectUrls wheel.encode.2)),
  ("entries", match wheel.entries with
    | none => .null
    | some entries => .arr (entries.map Entry.json).toArray)]

private def reasonJson : Outcome → Lean.Json
  | .badHeader field => Lean.Json.mkObj [("kind", .str "header"), ("item", .str field)]
  | .missingLicense name => Lean.Json.mkObj [("kind", .str "missing_license"), ("item", .str name)]
  | .unreadableLicense name => Lean.Json.mkObj [("kind", .str "unreadable_license"), ("item", .str name)]
  | .wrongLicense name => Lean.Json.mkObj [("kind", .str "wrong_license"), ("item", .str name)]
  | .badZip => Lean.Json.mkObj [("kind", .str "bad_zip")]
  | .ambiguousMetadata => Lean.Json.mkObj [("kind", .str "ambiguous")]
  | .undecodableMetadata => Lean.Json.mkObj [("kind", .str "undecodable")]
  | .unreadableMetadata => Lean.Json.mkObj [("kind", .str "unreadable_metadata")]
  | .licenseDeclarations => Lean.Json.mkObj [("kind", .str "declarations")]
  | .accepted => Lean.Json.mkObj [("kind", .str "accepted")]

private def resultJson : BatchOutcome → Lean.Json
  | .readyToStage => Lean.Json.mkObj [("kind", .str "ready")]
  | .badDigest index => Lean.Json.mkObj [("kind", .str "digest"), ("index", Lean.toJson index)]
  | .badWheel index reason => Lean.Json.mkObj [("kind", .str "wheel"), ("index", Lean.toJson index),
      ("reason", reasonJson reason)]

private def evaluate (wheels : List Wheel) : BatchOutcome := validateBatch policy 0 (wheels.map Wheel.encode)

private def batchRows : List Lean.Json := fixtures.map fun fixture => Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
  ("wheels", .arr (fixture.wheels.map Wheel.json).toArray),
  ("expected", resultJson (evaluate fixture.wheels))]

private structure StreamFixture where
  id : String
  chunks : List (List String)
  crcOk : Bool := true
  utf8Ok : Bool := true

private def streams : List StreamFixture := [
  { id := "ordinary_description", chunks := [["Name: hoimin\n", "\n"], ["description\n", "Name: body\n"]] },
  { id := "crlf_and_fold", chunks := [["Name: hoimin\r\n", "Subject: first\r\n"],
    ["\tsecond\r\n", "\r\n", "Subject: body\r\n"]] },
  { id := "bare_cr", chunks := [["Name: hoimin\r", "\r"], ["Name: body\r"]] },
  { id := "mixed_endings", chunks := [["Name: hoimin\r\n"], [], ["Subject: first\r", " continued\n"], ["\n"]] },
  { id := "unterminated_field", chunks := [["Name: hoimin\n"], ["Subject: last"]] },
  { id := "malformed_separator", chunks := [["Name: hoimin\n"], ["this is body\n", "Name: body\n"]] },
  { id := "nonascii_field_name_starts_body", chunks := [["Name: hoimin\n", "名: body\n", "Name: body\n"]] },
  { id := "space_in_field_name_starts_body", chunks := [["Name: hoimin\n", "Bad Name: body\n", "Name: body\n"]] },
  { id := "unix_envelope", chunks := [["From envelope\r\n"], ["Name: hoimin\r\n", "\r\n"]] },
  { id := "empty_field_name", chunks := [[": skipped\n", "Name: hoimin\n"], ["\n"]] },
  { id := "continuation_before_field", chunks := [["\tleading\n", "Name: hoimin\n"], ["\n"]] },
  { id := "blank_before_any_field", chunks := [["\r\n"], ["Name: body\n"]] },
  { id := "empty_member", chunks := [[], []] },
  { id := "unicode_body", chunks := [["Name: hoimin\n", "\n"], ["説明\n"]] },
  { id := "invalid_utf8_in_body", chunks := [["Name: hoimin\n", "\n"], ["description"]], utf8Ok := false },
  { id := "invalid_crc_in_body", chunks := [["Name: hoimin\n", "\n"], ["description"]], crcOk := false },
  { id := "invalid_crc_precedes_invalid_utf8", chunks := [["Name: hoimin\n", "\n"], ["description"]],
    crcOk := false, utf8Ok := false },
  { id := "structured_mime", chunks := [["Content-Type: multipart/mixed; boundary=part\r\n", "\r\n"],
    ["--part\r\n", "Content-Type: text/plain\r\n", "\r\n", "description\r\n", "--part--\r\n"]] }
]

private def streamRows : List Lean.Json := streams.map fun fixture =>
  let observed := readMetadata fixture.chunks fixture.crcOk fixture.utf8Ok
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str s!"stream_{fixture.id}"),
    ("stream", Lean.Json.mkObj [("lines", Lean.toJson fixture.chunks.flatten),
      ("crc_ok", Lean.toJson fixture.crcOk), ("utf8_ok", Lean.toJson fixture.utf8Ok)]),
    ("expected", match observed with
      | .crcError => .str "bad_crc"
      | .invalidUtf8 => .str "invalid_utf8"
      | .headers lines => Lean.toJson lines)]

private structure LicenseFixture where
  id : String
  chunks : List (List UInt8)
  reference : List UInt8

private def licenseStreams : List LicenseFixture := [
  ⟨"empty", [], []⟩,
  ⟨"empty_differs_from_newline", [], [10]⟩,
  ⟨"plain_bytes", [[65], [66, 0, 255]], [65, 66, 0, 255]⟩,
  ⟨"crlf_in_one_read", [[65, 13, 10, 66]], [65, 10, 66]⟩,
  ⟨"crlf_across_reads", [[65, 13], [10, 66]], [65, 10, 66]⟩,
  ⟨"crlf_as_single_byte_reads", [[65], [13], [10], [66]], [65, 10, 66]⟩,
  ⟨"checkout_crlf", [[65, 10], [66, 10]], [65, 13, 10, 66, 13, 10]⟩,
  ⟨"both_sides_crlf", [[65, 13], [10], [66, 13], [10]], [65, 13, 10, 66, 13, 10]⟩,
  ⟨"cr_cr_lf", [[65, 13], [13], [10, 66]], [65, 13, 13, 10, 66]⟩,
  ⟨"lone_cr_before_non_lf", [[65, 13], [66]], [65, 13, 66]⟩,
  ⟨"lone_cr_before_non_lf_mismatch", [[65, 13], [66]], [65, 66]⟩,
  ⟨"terminal_lone_cr", [[65], [13]], [65, 13]⟩,
  ⟨"terminal_lone_cr_mismatch", [[65], [13]], [65]⟩,
  ⟨"only_cr", [[13]], [13]⟩,
  ⟨"reference_has_extra_bytes", [[65, 13], [10]], [65, 10, 66]⟩,
  ⟨"candidate_has_extra_bytes", [[65, 13], [10, 66]], [65, 10]⟩,
  ⟨"first_read_mismatch", [[66], [13], [10, 67]], [65, 10, 67]⟩,
  ⟨"last_read_mismatch", [[65], [13], [10, 67]], [65, 10, 66]⟩
]

private def licenseRows : List Lean.Json := licenseStreams.map fun fixture =>
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str s!"license_stream_{fixture.id}"),
    ("license_stream", Lean.Json.mkObj [
      ("chunks", Lean.toJson (fixture.chunks.map (List.map UInt8.toNat))),
      ("reference", Lean.toJson (fixture.reference.map UInt8.toNat))]),
    ("expected", Lean.toJson (readLicense fixture.chunks fixture.reference true == .matched))]

private def corpus : String := String.join ((batchRows ++ streamRows ++ licenseRows).map
  fun row => row.compress ++ "\n")

private def mapHeaders (change : List Header → List Header) (wheel : Wheel) : Wheel :=
  { wheel with entries := wheel.entries.map (List.map fun entry => match entry.content with
    | .headers values => { entry with content := .headers (change values) }
    | _ => entry) }

private def variants : List (String × (List Wheel → BatchOutcome)) := [
  ("ignore_repeated_archive_paths", fun wheels => evaluate (wheels.map fun wheel =>
    { wheel with entries := wheel.entries.map (List.eraseDupsBy (fun a b => a.path == b.path)) })),
  ("deduplicate_metadata_headers", fun wheels => evaluate (wheels.map (mapHeaders List.eraseDups))),
  ("ignore_runtime_dependencies", fun wheels => evaluate (wheels.map (mapHeaders fun headers =>
    headers.filter (fun header => header.1.toLower != "requires-dist")))),
  ("check_all_digests_first", fun wheels => match wheels.findIdx? (fun wheel => !wheel.digestOK) with
    | some index => .badDigest index
    | none => evaluate wheels)
]

private def legacySmoke (wheel : Wheel) : Bool :=
  match wheel.encode.2 with
  | .unreadable => false
  | .readable members =>
    match members.filter (·.path.endsWith ".dist-info/METADATA") with
    | [⟨_, .metadata headers⟩] =>
      ((fieldValues headers "Requires-Python").head?.map (·.replace " " "")) == some policy.requiresPython &&
        (fieldValues headers "License-Expression").head? == some "Elastic-2.0" &&
        (fieldValues headers "Requires-Dist").isEmpty && fieldValues headers "Project-URL" == projectUrls
    | _ => false

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale wheel validation corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let some pair := licenseStreams.find? (·.id == "crlf_across_reads") | return 2
    unless readLicense pair.chunks pair.reference true == .matched &&
        pair.chunks.flatMap crlfToLf != crlfToLf pair.reference do
      IO.eprintln "missed normalization that treats each license read independently"
      return 2
    IO.println s!"normalizes_license_reads_independently: {pair.id}"
    let some body := streams.find? (·.id == "ordinary_description") | return 2
    let unchecked := (body.chunks.flatten.filter metadataHeaderLine)
    unless readMetadata body.chunks true true != .headers unchecked do
      IO.eprintln "missed metadata reader retaining body records that look like fields"
      return 2
    IO.println s!"retains_body_fields: {body.id}"
    for (name, simulate) in variants do
      if let some witness := fixtures.find? (fun fixture => simulate fixture.wheels != evaluate fixture.wheels) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed wheel validation variant: {name}"
        return 2
    let some rejectsReordered := fixtures.find? (fun fixture => fixture.wheels.any fun wheel =>
        smokeMetadata policy projectUrls wheel.encode.2 && !legacySmoke wheel) | do
      IO.eprintln "missed order-sensitive smoke variant"
      return 2
    let some acceptsDuplicate := fixtures.find? (fun fixture => fixture.wheels.any fun wheel =>
        legacySmoke wheel && !smokeMetadata policy projectUrls wheel.encode.2) | do
      IO.eprintln "missed first-header smoke variant"
      return 2
    IO.println s!"order_sensitive_smoke: {rejectsReordered.id}"
    IO.println s!"first_header_only_smoke: {acceptsDuplicate.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_wheel_validation --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.WheelValidationAuditMain

def main := ReleaseOracle.Cli.WheelValidationAuditMain.main
