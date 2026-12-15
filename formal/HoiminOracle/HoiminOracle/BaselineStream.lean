import HoiminOracle.BaselineDecoder

namespace HoiminOracle.BaselineOutput

-- EOF is true only when the last retained byte has actually arrived.
-- An early file end is a read failure and leaves the suffix undecoded.
def part (eof : Bool) (input : Bytes) : Batch :=
  if eof then ⟨decode input, .empty⟩ else scan .empty input

theorem decode_empty_iff (input : Bytes) : decode input = [] ↔ input = [] := by
  constructor
  · intro empty
    obtain ⟨_, used, raw, silent⟩ := scan_covers .empty input empty_valid
    obtain ⟨body, last⟩ := List.append_eq_nil_iff.mp empty
    have final : (scan .empty input).pending = .empty := by
      unfold flush at last
      split at last
      · assumption
      · contradiction
    simpa only [Pending.raw, List.nil_append, silent.mp body, final] using raw
  · rintro rfl; rfl

theorem part_covers (eof : Bool) (input : Bytes) : Covers input (part eof input) := by
  cases eof with
  | false => exact scan_covers .empty input empty_valid
  | true => exact ⟨empty_valid, input, (List.append_nil input).symm, decode_empty_iff input⟩

theorem part_append (eof : Bool) (a b : Bytes) :
    part eof (a ++ b) =
      let first := scan .empty a
      let tail := part eof (first.pending.raw ++ b)
      ⟨first.text ++ tail.text, tail.pending⟩ := by
  cases eof with
  | true =>
    simp only [part, ↓reduceIte]
    rw [stable_prefix]
  | false =>
    have good := (scan_covers .empty a empty_valid).1
    simp only [part, Bool.false_eq_true, ↓reduceIte, rescan _ b good]
    exact scan_append .empty a b

structure Entry where
  offset : Nat
  raw : Bytes
  text : Scalars
  deriving BEq

inductive Aligned : Nat → List Entry → Prop
  | nil (offset : Nat) : Aligned offset []
  | cons (offset : Nat) (raw : Bytes) (text : Scalars) (rest : List Entry)
      (used : raw ≠ []) (visible : text ≠ [])
      (tail : Aligned (offset + raw.length) rest) :
      Aligned offset (⟨offset, raw, text⟩ :: rest)

structure Transcript where
  events : List Entry
  pending : Bytes
  deriving BEq

def prepend (offset : Nat) (raw : Bytes) (text : Scalars) (tail : Transcript) : Transcript :=
  if raw.isEmpty then tail else ⟨⟨offset, raw, text⟩ :: tail.events, tail.pending⟩

def stream (eof : Bool) (offset : Nat) (carry : Bytes) : List Bytes → Transcript
  | [] => ⟨[], carry⟩
  | chunk :: rest =>
    let input := carry ++ chunk
    let batch := part (eof && rest.isEmpty) input
    let n := input.length - batch.pending.raw.length
    prepend offset (input.take n) batch.text (stream eof (offset + n) batch.pending.raw rest)

structure Correct (offset : Nat) (input : Bytes) (expected : Batch) (t : Transcript) : Prop where
  aligned : Aligned offset t.events
  raw : t.events.flatMap Entry.raw ++ t.pending = input
  text : t.events.flatMap Entry.text = expected.text
  pending : t.pending = expected.pending.raw

private theorem combine (offset : Nat) (input bytes : Bytes) (batch last : Batch)
    (tail : Transcript) (covers : Covers input batch)
    (ok : Correct (offset + (input.length - batch.pending.raw.length))
      (batch.pending.raw ++ bytes) last tail) :
    Correct offset (input ++ bytes) ⟨batch.text ++ last.text, last.pending⟩
      (prepend offset (input.take (input.length - batch.pending.raw.length)) batch.text tail) := by
  obtain ⟨_, used, rfl, silent⟩ := covers
  simp only [List.length_append, Nat.add_sub_cancel, List.take_left] at ok ⊢
  cases used with
  | nil =>
    have empty := silent.mpr rfl
    simpa [empty, prepend] using
      (show Correct offset (batch.pending.raw ++ bytes) ⟨last.text, last.pending⟩ tail from
        ⟨ok.aligned, ok.raw, ok.text, ok.pending⟩)
  | cons b rest =>
    refine ⟨Aligned.cons _ _ _ _ (by simp) (fun bad => by have := silent.mp bad; contradiction)
      ok.aligned, ?_, ?_, ok.pending⟩
    · simp [prepend, List.append_assoc, ok.raw]
    · simp [prepend, ok.text]

theorem stream_correct (eof : Bool) (offset : Nat) (carry : Bytes) (reads : List Bytes)
    (initial : reads = [] → carry = []) :
    Correct offset (carry ++ reads.flatten) (part eof (carry ++ reads.flatten))
      (stream eof offset carry reads) := by
  induction reads generalizing offset carry with
  | nil =>
    rw [initial rfl]
    cases eof <;> exact ⟨.nil _, rfl, rfl, rfl⟩
  | cons chunk rest ih =>
    rw [List.flatten_cons, ← List.append_assoc]
    cases rest with
    | nil =>
      rw [List.flatten_nil, List.append_nil]
      let a := carry ++ chunk
      let r := part eof a
      have base : Correct (offset + (a.length - r.pending.raw.length))
          (r.pending.raw ++ []) ⟨[], r.pending⟩ ⟨[], r.pending.raw⟩ :=
        ⟨.nil _, by simp, rfl, rfl⟩
      have h := combine offset a [] r _ _ (part_covers eof a) base
      simpa [stream, a, r] using h
    | cons x xs =>
      rw [part_append, stream, show (eof && (x :: xs).isEmpty) = false by simp]
      exact combine offset _ _ _ _ _ (part_covers false (carry ++ chunk))
        (ih _ _ (by simp))

theorem complete (reads : List Bytes) :
    let t := stream true 0 [] reads
    Aligned 0 t.events ∧ t.events.flatMap Entry.raw = reads.flatten ∧
      t.events.flatMap Entry.text = decode reads.flatten ∧ t.pending = [] := by
  have ok := stream_correct true 0 [] reads (by simp)
  refine ⟨ok.aligned, ?_, ok.text, ok.pending⟩
  simpa [ok.pending, part, Pending.raw] using ok.raw

theorem interrupted (reads : List Bytes) :
    let t := stream false 0 [] reads
    Aligned 0 t.events ∧ t.events.flatMap Entry.raw ++ t.pending = reads.flatten ∧
      t.pending.length ≤ 3 ∧ ∀ more : Bytes,
        decode (reads.flatten ++ more) = t.events.flatMap Entry.text ++ decode (t.pending ++ more) := by
  have ok := stream_correct false 0 [] reads (by simp)
  refine ⟨ok.aligned, ok.raw, ?_, ?_⟩
  · rw [ok.pending]
    exact pending_bound _ (part_covers _ _).1
  · intro more
    rw [ok.text, ok.pending]
    exact stable_prefix reads.flatten more

theorem event_offsets (offset : Nat) (events : List Entry) (ok : Aligned offset events)
    (before after : List Entry) (item : Entry) (split : events = before ++ item :: after) :
    item.offset = offset + (before.flatMap Entry.raw).length ∧
      item.offset + item.raw.length ≤ offset + (events.flatMap Entry.raw).length ∧
      item.raw ≠ [] ∧ item.text ≠ [] := by
  induction ok generalizing before with
  | nil => cases before <;> contradiction
  | cons off bytes text tail used visible rest ih =>
    cases before with
    | nil =>
      simp only [List.nil_append, List.cons.injEq] at split
      obtain ⟨rfl, rfl⟩ := split
      simp [used, visible]
    | cons head previous =>
      simp only [List.cons_append, List.cons.injEq] at split
      obtain ⟨rfl, eq⟩ := split
      have h := ih previous eq
      simp only [List.flatMap_cons, List.length_append]
      exact ⟨by rw [h.1, Nat.add_assoc], by rw [← Nat.add_assoc]; exact h.2.1, h.2.2⟩

end HoiminOracle.BaselineOutput
