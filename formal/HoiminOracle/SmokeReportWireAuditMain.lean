import HoiminOracle.SmokeReportWireModel
import Lean.Data.Json

open HoiminOracle.SmokeReportWire
open Lean (Json toJson)

private def started := "{\"kind\":\"run_started\"}"
private def mutant := "{\"kind\":\"mutant_finished\",\"file\":\"ソース.py\",\"outcome\":{\"executed\":{\"termination\":{\"Exit\":1},\"output_state\":\"complete\"}}}"
private def finished := "{\"kind\":\"run_finished\",\"complete\":true,\"exit_code\":0}"
private def incomplete := "{\"kind\":\"run_finished\",\"complete\":false,\"exit_code\":0}"

private def runLines (newline : String) (last := finished) (terminated := true) : String :=
  String.intercalate newline [started, mutant, last] ++ if terminated then newline else ""

private inductive Encoding | complete | truncated | trailing | plain
  deriving DecidableEq

private structure Fixture where
  id : String
  stdout : String
  report : String
  encoding : Encoding := .complete
  completedRun : Bool := true

private def lf := runLines "\n"
private def crlf := runLines "\r\n"
private def cr := runLines "\r"

private def separators : List (String × Char) :=
  [("nel", Char.ofNat 0x85), ("line_separator", Char.ofNat 0x2028),
   ("paragraph_separator", Char.ofNat 0x2029)]

private def recordFixtures : List Fixture := separators.flatMap fun (name, separator) =>
  let text := String.singleton separator
  let mutantWithSeparator := mutant.replace "ソース.py" ("ソース" ++ text ++ "名.py")
  let misplaced := runLines text
  { id := s!"{name}_between_json_objects", stdout := misplaced, report := misplaced } ::
    ([("lf", "\n"), ("crlf", "\r\n"), ("cr", "\r")] : List (String × String)).map
      fun (ending, newline) =>
        let wire := String.intercalate newline [started, mutantWithSeparator, finished] ++ newline
        { id := s!"{name}_inside_json_string_{ending}", stdout := wire, report := wire }

private def fixtures : List Fixture := [
  ⟨"identical_lf_is_accepted", lf, lf, .complete, true⟩,
  ⟨"identical_crlf_is_accepted", crlf, crlf, .complete, true⟩,
  ⟨"crlf_stdout_does_not_match_lf_report", crlf, lf, .complete, true⟩,
  ⟨"lf_stdout_does_not_match_crlf_report", lf, crlf, .complete, true⟩,
  ⟨"identical_cr_is_accepted", cr, cr, .complete, true⟩,
  ⟨"cr_stdout_does_not_match_lf_report", cr, lf, .complete, true⟩,
  ⟨"equal_mixed_newlines_are_accepted", started ++ "\r\n" ++ mutant ++ "\r" ++ finished ++ "\n",
      started ++ "\r\n" ++ mutant ++ "\r" ++ finished ++ "\n", .complete, true⟩,
  ⟨"missing_final_newline_is_a_byte_mismatch", lf, runLines "\n" finished false, .complete, true⟩,
  ⟨"truncated_frame_is_rejected", crlf, crlf, .truncated, true⟩,
  ⟨"trailing_frame_is_rejected", lf, lf, .trailing, true⟩,
  ⟨"plain_report_is_rejected", lf, lf, .plain, true⟩,
  ⟨"matching_bytes_still_require_completed_run", runLines "\r\n" incomplete,
      runLines "\r\n" incomplete, .complete, false⟩
] ++ recordFixtures

private def frame (fixture : Fixture) : Frame :=
  match fixture.encoding with
  | .complete => .complete fixture.report.toUTF8.data.toList
  | .truncated => .truncated
  | .trailing => .trailing
  | .plain => .invalid

private def encodingName : Encoding → String
  | .complete => "complete" | .truncated => "truncated" | .trailing => "trailing" | .plain => "plain"

private def parsesRecords (stdout : String) (unicodeLines := false) : Bool :=
  (records stdout.toList unicodeLines).all fun row =>
    row.isEmpty || (Lean.Json.parse (String.ofList row)).isOk

private def observe (fixture : Fixture) (textPipe := false) (unicodeLines := false) : Bool :=
  accepts fixture.stdout.toUTF8.data.toList (frame fixture) fixture.completedRun textPipe &&
    parsesRecords fixture.stdout unicodeLines

private def fixtureJson (fixture : Fixture) : Json :=
  Json.mkObj [
    ("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("stdout", .str fixture.stdout), ("report", .str fixture.report),
    ("encoding", .str (encodingName fixture.encoding)),
    ("jsonl_valid", toJson (parsesRecords fixture.stdout)), ("expected", toJson (observe fixture))]

private def corpus : String :=
  String.join (fixtures.map fun fixture => (fixtureJson fixture).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus; return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale smoke report wire corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let some falseAcceptance := fixtures.find? (fun fixture => observe fixture true && !observe fixture) | do
      IO.eprintln "normalizing stdout did not hide a byte mismatch"
      return 2
    let some falseRejection := fixtures.find? (fun fixture => !observe fixture true && observe fixture) | do
      IO.eprintln "normalizing stdout did not reject identical bytes"
      return 2
    let some wrongBoundary := fixtures.find? (fun fixture => observe fixture false true && !observe fixture) | do
      IO.eprintln "Unicode line splitting did not accept a misplaced separator"
      return 2
    let some brokenString := fixtures.find? (fun fixture => !observe fixture false true && observe fixture) | do
      IO.eprintln "Unicode line splitting did not break a JSON string"
      return 2
    IO.println s!"normalization_accepts_different_bytes: {falseAcceptance.id}"
    IO.println s!"normalization_rejects_identical_bytes: {falseRejection.id}"
    IO.println s!"unicode_splitting_accepts_misplaced_separator: {wrongBoundary.id}"
    IO.println s!"unicode_splitting_rejects_valid_string: {brokenString.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_smoke_report_wire --output PATH | --check PATH | --sensitivity"
    return 2
