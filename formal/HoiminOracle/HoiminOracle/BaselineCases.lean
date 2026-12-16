import HoiminOracle.BaselineTerminal
import HoiminOracle.BaselineLoop
import HoiminOracle.BaselineLossy

namespace HoiminOracle.BaselineOutput

structure Input where
  reads : List Bytes
  missing : Nat := 0

-- All partitions into nonempty reads, including the unsplit input.
def partitions : Bytes → List (List Bytes)
  | [] => [[]]
  | b :: rest => (partitions rest).flatMap fun chunks =>
    match chunks with
    | [] => [[[b]]]
    | first :: tail => [(b :: first) :: tail, [b] :: first :: tail]

def examples : List Bytes :=
  [[], [0], [0x80], [0xc2], [0xc2, 0x80], [0xdf, 0xbf], [0xc0, 0xaf],
   [0xe0, 0x9f, 0x80], [0xe0, 0xa0, 0x80], [0xed, 0x9f, 0xbf], [0xed, 0xa0, 0x80],
   [0xef, 0xbf, 0xbd], [0xef, 0xbb, 0xbf], [0xe2, 0x82, 65], [65, 0xe2, 0x82],
   [0xf0, 0x90, 0x80, 0x80], [0xf0, 0x8f, 0xbf, 0xbf], [0xf4, 0x8f, 0xbf, 0xbf],
   [0xf4, 0x90, 0x80, 0x80], [0xf5, 0x80, 0x80, 0x80],
   [0xf0, 0x9f, 0xa6, 0x80], [0xf0, 0x9f, 0xc2, 0xa2], [0xf0, 0x9f, 0xa6, 0x1b],
   [65, 0xf0, 0x9f, 0xa6], [0xff, 0x0d, 9, 10], [0, 0x1b, 0x7f, 0xc2, 0x9f],
   [0x80, 0xc3, 0xa9, 0xe3, 0x81, 0x82]]

-- For each prefix, try all possible following bytes. ASCII A separates
-- the probes so each starts with a fresh decoder.
def contexts : List Bytes :=
  [[], [0xc2], [0xe0], [0xe1], [0xed], [0xf0], [0xf1], [0xf4],
   [0xe0, 0xa0], [0xed, 0x9f], [0xf0, 0x90], [0xf4, 0x8f], [0xf0, 0x90, 0x80]]

def sweep (pre : Bytes) (group : Nat) : Input :=
  let batch := (List.range 16).flatMap fun i => pre ++ [16 * group + i, 65]
  let first := pre.length + 1
  ⟨[batch.take first, batch.drop first], 0⟩

def inputs : List Input :=
  (examples.flatMap fun bytes => (partitions bytes).flatMap fun reads =>
    [⟨reads, 0⟩, ⟨reads, 2⟩]) ++
  contexts.flatMap fun pre => (List.range 16).map (sweep pre)

-- Run the word loop with the actual declared size. Repeat interrupted
-- reads with the largest possible declaration, without padding the file.
def wordCheck (i : Input) : Bool :=
  let expected := stream (i.missing == 0) 0 [] i.reads
  let n := i.reads.flatten.length
  let check := fun (missing : Nat) =>
    let retained := UInt64.ofNat (n + missing)
    match Loop.run 0 retained [] i.reads with
    | none => false
    | some r =>
      r.output == expected && r.remaining.toNat == missing &&
        r.offset.toNat + r.output.pending.length == n
  check i.missing && (i.missing == 0 || check (2^64 - 1 - n))

-- Execute both algorithms on the same buffer for each read, including
-- the carried bytes and the revalidation performed before copying text.
private def retryReads (completeFile : Bool) (carry : Bytes) : List Bytes → Bool
  | [] => true
  | chunk :: rest =>
    let bytes := carry ++ chunk
    let eof := completeFile && rest.isEmpty
    let r := Utf8.validate bytes
    let actual := Utf8.decodePrefix eof bytes
    let pending := bytes.drop actual.consumed
    decide (Utf8.validate (bytes.take r.validUpTo) = ⟨r.validUpTo, r.text, .complete⟩) &&
      decide (actual = Utf8.expected eof bytes) &&
      pending == (part eof bytes).pending.raw && retryReads completeFile pending rest

def retryCheck (i : Input) : Bool := retryReads (i.missing == 0) [] i.reads

def sensitivity : Bool :=
  let split := stream true 0 [] [[65, 0xf0], [0x9f], [0xa6, 0x80, 0xc2], [66]]
  let short := stream false 0 [] [[65, 0xe2], [0x82]]
  split.events.map Entry.offset == [0, 1, 5] &&
    split.events.flatMap Entry.text == [65, 0x1f980, replacement, 66] &&
    short.pending == [0xe2, 0x82] && short.events.flatMap Entry.text == [65] &&
    decode [65, 0xe2, 0x82] == [65, replacement] &&
    decode [0xed, 0xa0, 0x80] == [replacement, replacement, replacement] &&
    render [9, 10, 13, 27] == [9, 10, 92, 114, 92, 117, 123, 49, 98, 125]

theorem detects_incorrect_retry_flush_and_offsets : sensitivity = true := by decide +kernel

end HoiminOracle.BaselineOutput
