import ReleaseOracle.ReleaseChecksumModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseChecksumAuditMain

open ReleaseOracle.ReleaseChecksum

private def filenames : List String := [
  "hoimin-1.2.3-py3-none-macosx_11_0_arm64.whl",
  "hoimin-1.2.3-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl",
  "hoimin-1.2.3-py3-none-win_amd64.whl",
  "hoimin-v1.2.3-linux-x86_64-standalone.cdx.json",
  "hoimin-v1.2.3-linux-x86_64-wheel.cdx.json",
  "hoimin-v1.2.3-linux-x86_64.tar.gz",
  "hoimin-v1.2.3-macos-aarch64-standalone.cdx.json",
  "hoimin-v1.2.3-macos-aarch64-wheel.cdx.json",
  "hoimin-v1.2.3-macos-aarch64.tar.gz",
  "hoimin-v1.2.3-windows-x86_64-standalone.cdx.json",
  "hoimin-v1.2.3-windows-x86_64-wheel.cdx.json",
  "hoimin-v1.2.3-windows-x86_64.zip"
]

private def digestToken (c : Char) : String := String.ofList (List.replicate 64 c)

private def assets : List Entry :=
  (filenames.zip "123456789abc".toList).map (fun (name, token) => ⟨name, digestToken token⟩)

private def canonical : String := render (order assets)

private def withBreak (delimiter : String) (last := true) : String :=
  String.intercalate delimiter ((order assets).map (String.ofList ∘ renderRow)) ++
    if last then delimiter else ""

private def extraRow (name : String) : String := render [⟨name, digestToken '0'⟩]

private def changeDigest (entry : Entry) : Entry := { entry with digest := digestToken '0' }

private structure Fixture where
  id : String
  input : Input
  corruptDownload : Bool := false

private def fixtures : List Fixture := [
  ⟨"canonical", .text canonical, false⟩,
  ⟨"no_manifest", .absent, false⟩,
  ⟨"invalid_utf8", .undecodable, false⟩,
  ⟨"reordered_rows", .text (render (order assets).reverse), false⟩,
  ⟨"crlf", .text (withBreak "\r\n"), false⟩,
  ⟨"cr", .text (withBreak "\r"), false⟩,
  ⟨"line_tabulation", .text (withBreak "\x0b"), false⟩,
  ⟨"unicode_separator", .text (withBreak "\u2028"), false⟩,
  ⟨"no_final_lf", .text (withBreak "\n" false), false⟩,
  ⟨"extra_nonwheel", .text (canonical ++ extraRow "extra.txt"), false⟩,
  ⟨"uppercase_wheel_suffix", .text (canonical ++ extraRow "extra.WHL"), false⟩,
  ⟨"changed_nonwheel_digest", .text (render (assets.map (fun entry =>
    if entry.name.endsWith ".whl" then entry else changeDigest entry))), false⟩,
  ⟨"duplicate_nonwheel", .text (canonical ++ render (assets.drop 3 |>.take 1)), false⟩,
  ⟨"unknown_nonwheel_with_bad_syntax", .text (canonical ++ extraRow "nested/extra.txt"), false⟩,
  ⟨"uppercase_nonwheel_digest", .text (canonical ++ s!"{digestToken 'A'}  extra.txt\n"), false⟩,
  ⟨"third_space_in_nonwheel", .text (canonical ++ s!"{digestToken '0'}   extra.txt\n"), false⟩,
  ⟨"blank_line", .text (canonical ++ "\n"), false⟩,
  ⟨"extra_wheel", .text (canonical ++ extraRow "extra.whl"), true⟩,
  ⟨"missing_wheel_row", .text (render (assets.drop 1)), false⟩,
  ⟨"changed_wheel_digest", .text (render (assets.map (fun entry =>
    if entry.name.endsWith ".whl" then changeDigest entry else entry))), false⟩,
  ⟨"corrupt_download", .text canonical, true⟩
]

private def Fixture.measured (fixture : Fixture) : List Entry :=
  let wheels := wheelRows assets
  if fixture.corruptDownload then wheels.modify 0 changeDigest else wheels

private def resultName : PyPIResult → String
  | .absent => "absent"
  | .undecodable => "undecodable"
  | .invalidRows => "invalid_rows"
  | .wrongInventory => "wrong_inventory"
  | .wrongDigest => "wrong_digest"
  | .accepted => "accepted"

private def inputJson : Input → Lean.Json
  | .absent => Lean.Json.mkObj [("kind", .str "absent")]
  | .undecodable => Lean.Json.mkObj [("kind", .str "undecodable")]
  | .text contents => Lean.Json.mkObj [("kind", .str "text"), ("contents", .str contents)]

private def checksumRows : List Lean.Json := fixtures.map fun fixture => Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
  ("assets", Lean.Json.mkObj (assets.map fun asset => (asset.name, .str asset.digest))),
  ("input", inputJson fixture.input), ("corrupt_download", Lean.toJson fixture.corruptDownload),
  ("github", Lean.toJson (verifyGitHub assets fixture.input)),
  ("pypi", .str (resultName (verifyPyPI fixture.measured fixture.input)))]

private structure StreamFixture where
  id : String
  text : String
  chunkBytes : Nat := 3
  approval : String := "matching"
  invalidSuffix : List UInt8 := []

private def wireRow (name : String) (digest : Char := '0') : String :=
  s!"{digestToken digest}  {name}"

private def streamFixtures : List StreamFixture :=
  let wheel := wireRow "first.whl"
  let archive := wireRow "other.tar.gz"
  let delimiters := ["\n", "\r", "\r\n", "\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\u0085", "\u2028", "\u2029"]
  let allBreaks := String.join (delimiters.zipIdx.map fun (ending, index) => wireRow s!"wheel-{index}.whl" ++ ending)
  [
    { id := "empty_unapproved", text := "", approval := "none" },
    { id := "empty_approved", text := "" },
    { id := "no_final_linebreak", text := wheel },
    { id := "split_crlf", text := wheel ++ "\r\n" ++ archive, chunkBytes := 1 },
    { id := "terminal_crlf", text := wheel ++ "\r\n", chunkBytes := 1 },
    { id := "terminal_cr", text := wheel ++ "\r", chunkBytes := 2 },
    { id := "all_unicode_linebreaks", text := allBreaks, chunkBytes := 1 },
    { id := "mixed_lines", text := archive ++ "\u0085" ++ wheel ++ "\r\n" },
    { id := "blank_before_rows", text := "\r\n" ++ wheel },
    { id := "interior_blank", text := wheel ++ "\r\n\u2028" ++ archive },
    { id := "terminal_blank", text := wheel ++ "\n\n" },
    { id := "unit_separator_is_not_a_break", text := wheel ++ "\x1f" ++ archive },
    { id := "duplicate_nonwheel_with_different_digest", text := archive ++ "\n" ++ wireRow "other.tar.gz" '1' },
    { id := "duplicate_wheel", text := wheel ++ "\r" ++ wheel },
    { id := "uppercase_suffix_is_nonwheel", text := wireRow "other.WHL" ++ "\n" ++ wheel },
    { id := "bad_unrelated_name", text := wheel ++ "\n" ++ wireRow "nested/other.tar.gz" },
    { id := "uppercase_digest", text := wireRow "first.whl" 'A' },
    { id := "unapproved_suffix_encoding", text := wheel ++ "\n", approval := "none", invalidSuffix := [255] },
    { id := "utf8_wins_over_bad_row", text := "malformed\n" ++ wheel ++ "\r\n", invalidSuffix := [255] },
    { id := "digest_wins_over_utf8_and_bad_row", text := "malformed\n" ++ wheel ++ "\n",
      approval := "mismatch", invalidSuffix := [255] },
    { id := "digest_wins_over_bad_row", text := "malformed\n", approval := "mismatch" },
    { id := "incomplete_utf8_at_eof", text := wheel ++ "\u2028", chunkBytes := 1, invalidSuffix := [226, 130] }
  ]

private def streamRows : List Lean.Json := streamFixtures.map fun fixture =>
  let bytes := fixture.text.toUTF8.data.toList ++ fixture.invalidSuffix
  let chars := fixture.text.toList
  let chunks := [chars.take fixture.chunkBytes, chars.drop fixture.chunkBytes]
  let expected := scanManifest chunks (fixture.approval != "mismatch") fixture.invalidSuffix.isEmpty
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str s!"scan_{fixture.id}"),
    ("stream", Lean.Json.mkObj [("wire", Lean.toJson (bytes.map UInt8.toNat)),
      ("chunk_bytes", Lean.toJson fixture.chunkBytes), ("approval", .str fixture.approval)]),
    ("expected", match expected with
      | .wrongDigest => .str "wrong_digest"
      | .invalidUtf8 => .str "undecodable"
      | .invalidRows => .str "invalid_rows"
      | .wheelChecksums rows => Lean.Json.mkObj (rows.map fun row => (row.name, .str row.digest)))]

private def corpus : String := String.join ((checksumRows ++ streamRows).map fun row => row.compress ++ "\n")

private def variants : List (String × (Fixture → PyPIResult)) := [
  ("require_canonical_for_pypi", fun fixture => match verifyPyPI fixture.measured fixture.input with
    | .accepted => if verifyGitHub assets fixture.input then .accepted else .invalidRows
    | failure => failure),
  ("skip_nonwheel_validation", fun fixture => match fixture.input with
    | .text contents =>
      let onlyWheels := wheelRows ((splitRows contents.toList [] false).filterMap parseRow)
      verifyPyPI fixture.measured (.text (render onlyWheels))
    | other => verifyPyPI fixture.measured other),
  ("accept_wheel_names_without_digests", fun fixture =>
    match verifyPyPI fixture.measured fixture.input with | .wrongDigest => .accepted | result => result)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release checksum corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let splitPair := [((wireRow "first.whl").toList ++ ['\r']), '\n' :: (wireRow "other.tar.gz").toList]
    let independently := collectWheels [] (splitPair.flatMap (fun chars => splitRows chars [] false))
    unless independently.isNone &&
        scanManifest splitPair true true == .wheelChecksums [⟨"first.whl", digestToken '0'⟩] do
      IO.eprintln "missed treating CR and LF in separate reads as two line breaks"
      return 2
    IO.println "separate_crlf_across_reads: split_crlf"
    for (name, evaluate) in variants do
      if let some witness := fixtures.find? (fun fixture => evaluate fixture != verifyPyPI fixture.measured fixture.input) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release checksum variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_checksum --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseChecksumAuditMain

def main := ReleaseOracle.Cli.ReleaseChecksumAuditMain.main
