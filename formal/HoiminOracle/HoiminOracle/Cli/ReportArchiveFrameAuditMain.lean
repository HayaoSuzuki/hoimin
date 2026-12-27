import HoiminOracle.ReportArchiveFrameModel
import Lean.Data.Json

namespace HoiminOracle.Cli.ReportArchiveFrameAuditMain

open HoiminOracle.ReportArchiveFrame

private def frameLimit : Nat := 4096

private structure Fixture where
  id : String
  runs : List (Frame × Nat)

private def fixtures : List Fixture := [
  ⟨"empty_file", []⟩,
  ⟨"only_skippable", [(.skippable, 1)]⟩,
  ⟨"empty_data_frame", [(.data 0, 1)]⟩,
  ⟨"mixed_frames", [(.skippable, 1), (.data 1, 1), (.data 0, 1), (.data 1, 1)]⟩,
  ⟨"full_skippable_at_eof", [(.skippable, frameLimit)]⟩,
  ⟨"exact_limit_at_eof", [(.skippable, frameLimit - 2), (.data 1, 1), (.data 0, 1)]⟩,
  ⟨"skippable_uses_last_credit", [(.skippable, frameLimit), (.data 1, 1)]⟩,
  ⟨"empty_uses_last_credit", [(.data 0, frameLimit), (.data 1, 1)]⟩,
  ⟨"dictionary_at_last_credit", [(.data 0, frameLimit - 1), (.dictionary, 1)]⟩,
  ⟨"overflow_precedes_dictionary", [(.data 0, frameLimit), (.dictionary, 1)]⟩,
  ⟨"invalid_header_after_payload", [(.data 1, 1), (.invalid, 1), (.data 1, 1)]⟩,
  ⟨"dictionary_after_payload", [(.data 1, 1), (.dictionary, 1)]⟩,
  ⟨"oversized_window_after_payload", [(.data 1, 1), (.oversizedWindow, 1)]⟩,
  ⟨"frame_limit_precedes_oversized_window", [(.data 0, frameLimit), (.oversizedWindow, 1)]⟩
]

private def Fixture.events (fixture : Fixture) : List Event :=
  (fixture.runs.flatMap fun (frame, count) => List.replicate count (.frame frame)) ++ [.eof]

private def frameName : Frame → String
  | .data _ => "data"
  | .skippable => "skip"
  | .dictionary => "dictionary"
  | .oversizedWindow => "oversized_window"
  | .invalid => "invalid"

private def outcomeName : Outcome → String
  | .reading => "reading"
  | .complete => "complete"
  | .noDataFrame => "no_data_frame"
  | .frameLimit => "frame_limit"
  | .dictionary => "dictionary"
  | .windowLimit => "window_limit"
  | .invalid => "invalid"

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  let result := run frameLimit fixture.events
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"),
    ("id", .str fixture.id),
    ("frames", .arr (fixture.runs.map fun (frame, count) =>
      let fields := [("kind", .str (frameName frame)), ("count", Lean.toJson count)]
      Lean.Json.mkObj (match frame with
        | .data bytes => fields ++ [("bytes", Lean.toJson bytes)]
        | _ => fields)).toArray),
    ("expected", Lean.Json.mkObj [
      ("frames", Lean.toJson result.frames), ("decoded_bytes", Lean.toJson result.decodedBytes),
      ("saw_data", Lean.toJson result.sawData), ("outcome", .str (outcomeName result.outcome))])]

private structure HeaderFixture where
  id : String
  bytes : List UInt8
  literalBlock : Bool := false

private def littleEndianBytes (value : Nat) : Nat → List UInt8
  | 0 => []
  | width + 1 => UInt8.ofNat (value % 256) :: littleEndianBytes (value / 256) width

private def layoutFixtures : List HeaderFixture := ([0, 32] : List Nat).flatMap fun single =>
  (List.range 4).flatMap fun sizeFlag => (List.range 4).flatMap fun dictionaryFlag =>
    let ordinary := UInt8.ofNat (single + 64 * sizeFlag + dictionaryFlag)
    let header := DataHeader.layout ordinary
    let window := if header.singleSegment then [] else [0x68]
    let dictionary := List.replicate header.dictionaryBytes 0
    let singleSize := match header.sizeBytes with | 1 => 255 | 2 => 65535 | _ => DataHeader.windowLimit
    let size := littleEndianBytes (if header.singleSegment then singleSize else DataHeader.windowLimit + 1)
      header.sizeBytes
    let full := window ++ dictionary ++ size
    let present := window ++ (dictionary.dropLast ++ [1]) ++ size
    let name := s!"header_layout_{ordinary.toNat}"
    [⟨name, ordinary :: full, false⟩, ⟨name ++ "_short", ordinary :: full.dropLast, false⟩] ++
      if dictionaryFlag == 0 then [] else
        [⟨name ++ "_dictionary", ordinary :: present, false⟩]

private def headerFixtures : List HeaderFixture :=
  ((List.range 256).map fun descriptor =>
    ⟨s!"window_descriptor_{descriptor}", [0, UInt8.ofNat descriptor], true⟩) ++ layoutFixtures ++
  [⟨"missing_frame_header_descriptor", [], false⟩,
   ⟨"single_segment_one_byte_literal", [0x20, 1], true⟩,
   ⟨"single_segment_below_window_limit", 0xa0 :: littleEndianBytes (DataHeader.windowLimit - 1) 4, false⟩,
   ⟨"single_segment_above_window_limit", 0xa0 :: littleEndianBytes (DataHeader.windowLimit + 1) 4, false⟩,
   ⟨"single_segment_eight_byte_value_above_window_limit",
      0xe0 :: littleEndianBytes (DataHeader.windowLimit + 1) 8, false⟩,
   ⟨"single_segment_u64_max", 0xe0 :: List.replicate 8 255, false⟩,
   ⟨"refuse_dictionary_before_large_window", [0x01, 0x69, 1], false⟩,
   ⟨"require_all_size_bytes_before_dictionary", [0xa1, 1, 0, 0, 0x80], false⟩]

private def headerOutcome (admission : DataHeader.Admission) : Lean.Json := Lean.Json.mkObj
  (match admission with
    | .truncated => [("kind", .str "truncated")]
    | .dictionary => [("kind", .str "dictionary")]
    | .windowLimit => [("kind", .str "window_limit")]
    | .admitted length => [("kind", .str "admitted"), ("length", Lean.toJson length)])

private def HeaderFixture.json (fixture : HeaderFixture) : Lean.Json := Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "header-fixture"), ("id", .str fixture.id),
  ("header", Lean.toJson (fixture.bytes.map UInt8.toNat)),
  ("literal_block", Lean.toJson fixture.literalBlock),
  ("expected", headerOutcome (DataHeader.admit fixture.bytes))]

private def corpus : String :=
  String.join ((fixtures.map Fixture.json ++ headerFixtures.map HeaderFixture.json).map (·.compress ++ "\n"))

private def ignoresSkippableCredit (limit : Nat) (state : State) (event : Event) : State :=
  if event == .frame .skippable then state else step limit state event

private def acceptsPrefix (limit : Nat) (state : State) (event : Event) : State :=
  let next := step limit state event
  if next.decodedBytes > state.decodedBytes then { next with outcome := .complete } else next

private def treatsEmptyAsSkippable (limit : Nat) (state : State) (event : Event) : State :=
  step limit state (if event == .frame (.data 0) then .frame .skippable else event)

private def sensitivity : List (String × Bool) := [
  ("skippable_credit", differs ignoresSkippableCredit 1
    [.frame .skippable, .frame (.data 1), .eof]),
  ("prefix_acceptance", differs acceptsPrefix 2 [.frame (.data 1), .frame .invalid, .eof]),
  ("empty_data_frame", differs treatsEmptyAsSkippable 1 [.frame (.data 0), .eof]),
  ("window_limit_ignored", headerFixtures.any fun fixture =>
    DataHeader.admit fixture.bytes (2 ^ 64) != DataHeader.admit fixture.bytes),
  ("window_limit_exclusive", headerFixtures.any fun fixture =>
    DataHeader.admit fixture.bytes (DataHeader.windowLimit - 1) != DataHeader.admit fixture.bytes)]
where
  differs (broken : Nat → State → Event → State) (limit : Nat) (events : List Event) : Bool :=
    events.foldl (broken limit) initial != run limit events

def main (args : List String) : IO UInt32 := do
  unless sensitivity.all (·.2) do
    IO.eprintln "report archive frame sensitivity failed"
    return 2
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale report archive frame corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, detected) in sensitivity do IO.println s!"{name}={detected}"
    return 0
  | ["--stats"] =>
    let eventCount := fixtures.foldl (fun count fixture => count + fixture.events.length) 0
    let longest := fixtures.foldl (fun longest fixture => max longest fixture.events.length) 0
    IO.println s!"cases={fixtures.length} header_cases={headerFixtures.length} event_kinds=6 events={eventCount} max_depth={longest} frame_limit={frameLimit}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_report_archive_frame --output PATH | --check PATH | --sensitivity | --stats"
    return 2

end HoiminOracle.Cli.ReportArchiveFrameAuditMain

def main := HoiminOracle.Cli.ReportArchiveFrameAuditMain.main
