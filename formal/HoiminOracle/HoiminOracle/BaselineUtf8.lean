import HoiminOracle.BaselineStream

namespace HoiminOracle.BaselineOutput

private theorem start (a : Nat) (rest : Bytes) (p : Pending) (h : lead a = ⟨[], p⟩) :
    scan .empty (a :: rest) = scan p rest := by
  simp only [scan, feed, h, List.nil_append]

private theorem advance (bytes : Bytes) (v lo hi n b : Nat) (rest : Bytes)
    (ok : lo ≤ b ∧ b ≤ hi) (more : n ≠ 1) :
    scan (.more bytes v lo hi n) (b :: rest) =
      scan (.more (bytes ++ [b]) (v * 64 + (b - 128)) 128 191 (n - 1)) rest := by
  rw [scan, feed, ite_eq_left ok]
  simp [more]

private theorem finish (bytes : Bytes) (v lo hi b x : Nat)
    (ok : lo ≤ b ∧ b ≤ hi) (value : v * 64 + (b - 128) = x) :
    scan (.more bytes v lo hi 1) [b] = ⟨[x], .empty⟩ := by
  rw [scan, feed, ite_eq_left ok]
  simp [value, scan]

private theorem two (a b x : Nat) (leadOk : 194 ≤ a ∧ a ≤ 223)
    (last : 128 ≤ b ∧ b ≤ 191) (value : (a - 192) * 64 + (b - 128) = x) :
    scan .empty [a, b] = ⟨[x], .empty⟩ := by
  have h : lead a = ⟨[], .more [a] (a - 192) 128 191 1⟩ := by
    rw [lead, ite_eq_right (by omega), ite_eq_left leadOk]
  rw [start _ _ _ h]
  exact finish _ _ _ _ _ _ last value

private theorem three (a b c x : Nat) (leadOk : 224 ≤ a ∧ a ≤ 239)
    (mid : 128 ≤ b ∧ b ≤ 191) (shortest : a = 224 → 160 ≤ b)
    (scalar : a = 237 → b ≤ 159) (last : 128 ≤ c ∧ c ≤ 191)
    (value : ((a - 224) * 64 + (b - 128)) * 64 + (c - 128) = x) :
    scan .empty [a, b, c] = ⟨[x], .empty⟩ := by
  have h : lead a = ⟨[], .more [a] (a - 224) (if a = 224 then 160 else 128)
      (if a = 237 then 159 else 191) 2⟩ := by
    rw [lead, ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_left leadOk]
  rw [start _ _ _ h, advance _ _ _ _ _ _ _ (by split <;> split <;> omega) (by decide)]
  exact finish _ _ _ _ _ _ last value

private theorem four (a b c d x : Nat) (leadOk : 240 ≤ a ∧ a ≤ 244)
    (mid : 128 ≤ b ∧ b ≤ 191) (shortest : a = 240 → 144 ≤ b)
    (scalar : a = 244 → b ≤ 143) (next : 128 ≤ c ∧ c ≤ 191) (last : 128 ≤ d ∧ d ≤ 191)
    (value : (((a - 240) * 64 + (b - 128)) * 64 + (c - 128)) * 64 + (d - 128) = x) :
    scan .empty [a, b, c, d] = ⟨[x], .empty⟩ := by
  have h : lead a = ⟨[], .more [a] (a - 240) (if a = 240 then 144 else 128)
      (if a = 244 then 143 else 191) 3⟩ := by
    rw [lead, ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_right (by omega), ite_eq_left leadOk]
  rw [start _ _ _ h, advance _ _ _ _ _ _ _ (by split <;> split <;> omega) (by decide),
    advance _ _ _ _ _ _ _ next (by decide)]
  exact finish _ _ _ _ _ _ last value

theorem roundtrip_char (c : Char) :
    scan .empty ((String.utf8EncodeChar c).map UInt8.toNat) = ⟨[c.val.toNat], .empty⟩ := by
  have valid := c.valid
  simp only [UInt32.isValidChar, Nat.isValidChar] at valid
  simp only [String.utf8EncodeChar]
  split
  · have small : c.val.toNat < 128 := by omega
    simp only [List.map_cons, List.map_nil, UInt8.toNat_ofNat', Nat.reducePow,
      Nat.mod_eq_of_lt (show c.val.toNat < 256 by omega), scan, feed, lead, ite_eq_left small]
    rfl
  split
  · simp only [List.map_cons, List.map_nil, UInt8.toNat_ofNat', Nat.reducePow]
    apply two <;> omega
  split
  · simp only [List.map_cons, List.map_nil, UInt8.toNat_ofNat', Nat.reducePow]
    apply three <;> omega
  · simp only [List.map_cons, List.map_nil, UInt8.toNat_ofNat', Nat.reducePow]
    apply four <;> omega

private theorem scan_chars (cs : List Char) :
    scan .empty ((cs.flatMap String.utf8EncodeChar).map UInt8.toNat) =
      ⟨cs.map Char.toNat, .empty⟩ := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    rw [List.flatMap_cons, List.map_append, scan_append, roundtrip_char]
    simp [ih]

theorem scan_string (s : String) :
    scan .empty (s.toUTF8.data.toList.map UInt8.toNat) = ⟨s.toList.map Char.toNat, .empty⟩ := by
  rw [String.toUTF8_eq_toByteArray, ← String.utf8Encode_toList, List.utf8Encode]
  exact scan_chars _

theorem string_stream (s : String) (reads : List Bytes)
    (parts : reads.flatten = s.toUTF8.data.toList.map UInt8.toNat) :
    (stream true 0 [] reads).events.flatMap Entry.text = s.toList.map Char.toNat := by
  rw [(complete reads).2.2.1, parts, decode, scan_string]
  simp [flush]

end HoiminOracle.BaselineOutput
