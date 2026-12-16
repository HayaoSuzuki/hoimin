import HoiminOracle.BaselineStream
import HoiminOracle.SpoolCounter

namespace HoiminOracle.BaselineOutput

def digit (v : Nat) : Nat := if v < 10 then 48 + v else 87 + v

-- Terminal diagnostics keep tabs and line feeds. Rust escape_default
-- uses a short escape for CR and lowercase hexadecimal for other controls.
def escape (x : Nat) : Scalars :=
  if x = 9 ∨ x = 10 then [x]
  else if x = 13 then [92, 114]
  else if x < 32 ∨ (127 ≤ x ∧ x ≤ 159) then
    let digits := if x < 16 then [digit x] else [digit (x / 16), digit (x % 16)]
    [92, 117, 123] ++ digits ++ [125]
  else [x]

def render (text : Scalars) : Scalars := text.flatMap escape

def Allowed (x : Nat) : Prop := x = 9 ∨ x = 10 ∨ (32 ≤ x ∧ (x < 127 ∨ 159 < x))

private theorem digit_safe (n : Nat) (small : n < 16) : Allowed (digit n) := by
  unfold digit Allowed
  split <;> omega

theorem escaped_allowed (x : Nat) : ∀ y ∈ escape x, Allowed y := by
  unfold escape
  split
  · simp [Allowed]; omega
  split
  · simp [Allowed]
  split
  · split
    · simp [show Allowed (digit x) from digit_safe _ (by omega)]
      all_goals simp [Allowed]
    · simp [show Allowed (digit (x / 16)) from digit_safe _ (by omega),
        show Allowed (digit (x % 16)) from digit_safe _ (by omega)]
      all_goals simp [Allowed]
  · simp [Allowed]; omega

theorem rendered_allowed (text : Scalars) : ∀ y ∈ render text, Allowed y := by
  intro y h
  obtain ⟨x, _, member⟩ := List.mem_flatMap.mp h
  exact escaped_allowed x y member

private theorem lead_cost (b : Nat) :
    (lead b).text.length + (lead b).pending.raw.length ≤ 1 := by
  unfold lead
  repeat' split
  all_goals simp [Pending.raw]

private theorem feed_cost (p : Pending) (b : Nat) (ok : Valid p) :
    (feed p b).text.length + (feed p b).pending.raw.length ≤ p.raw.length + 1 := by
  cases p with
  | empty => exact lead_cost b
  | more bytes v lo hi n =>
    have size : 0 < bytes.length ∧ 0 < n ∧ bytes.length + n ≤ 4 := ok.1
    simp only [feed]
    split
    · split <;> simp [Pending.raw]
    · have := lead_cost b
      simp only [List.length_cons, Pending.raw] at this ⊢
      omega

theorem scan_cost (p : Pending) (input : Bytes) (ok : Valid p) :
    (scan p input).text.length + (scan p input).pending.raw.length ≤
      p.raw.length + input.length := by
  induction input generalizing p with
  | nil => simp [scan]
  | cons b rest ih =>
    have first := feed_cost p b ok
    have last := ih _ (feed_covers p b ok).1
    simp only [scan, List.length_append, List.length_cons]
    omega

private theorem flush_cost (p : Pending) (ok : Valid p) : (flush p).length ≤ p.raw.length := by
  cases p with
  | empty => exact Nat.le_refl _
  | more bytes v lo hi n =>
    have size : 0 < bytes.length ∧ 0 < n ∧ bytes.length + n ≤ 4 := ok.1
    exact size.1

theorem part_cost (eof : Bool) (input : Bytes) :
    let r := part eof input
    r.text.length + r.pending.raw.length ≤ input.length := by
  have cost := scan_cost .empty input empty_valid
  have last := flush_cost _ (scan_covers .empty input empty_valid).1
  cases eof
  · simpa [part, Pending.raw] using cost
  · simp only [part, decode, ↓reduceIte, List.length_append, Pending.raw, List.length_nil] at *
    omega

-- Count Unicode scalars in the rendered body, excluding the event header.
theorem render_length (text : Scalars) : (render text).length ≤ 6 * text.length := by
  induction text with
  | nil => simp [render]
  | cons x xs ih =>
    have one : (escape x).length ≤ 6 := by
      unfold escape
      repeat' split
      all_goals simp
    change (escape x ++ render xs).length ≤ _
    rw [List.length_append, List.length_cons]
    omega

theorem read_bound (carry : Pending) (chunk : Bytes) (eof : Bool)
    (ok : Valid carry) (bounded : chunk.length ≤ 16384) :
    let r := part eof (carry.raw ++ chunk)
    (render r.text).length ≤ 6 * (16384 + 3) ∧ r.pending.raw.length ≤ 3 := by
  have previous := pending_bound _ ok
  have used := part_cost eof (carry.raw ++ chunk)
  have size := render_length (part eof (carry.raw ++ chunk)).text
  simp only [List.length_append] at used
  exact ⟨by omega, pending_bound _ (part_covers _ _).1⟩

open SpoolCounter SpoolPartialWrite SpoolReversal

-- Compose successful collection and diagnostic export. The spool bytes
-- may begin with a marker or with a continuation byte after truncation.
theorem exported_spool (capacity maximum block : Nat) (marker : Bytes)
    (chunks reads : List Bytes) (fits : capacity ≤ maximum) (positive : 0 < block)
    (file : finishByFlag block capacity (collect maximum capacity chunks).truncated marker
      (build capacity chunks) = some reads.flatten) :
    ((stream true 0 [] reads).events.flatMap fun e => render e.text) =
      render (decode (OutputRetention.finalBytes marker capacity chunks.flatten)) := by
  have eq := Option.some.inj (file.symm.trans
    (finish_all_streams maximum capacity block marker chunks fits positive).2.2)
  rw [← eq, ← (complete reads).2.2.1]
  simp [render, List.flatMap_assoc]

end HoiminOracle.BaselineOutput
