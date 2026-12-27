import HoiminOracle.BaselineLossy

namespace HoiminOracle.BaselineOutput

namespace Loop

-- One schedule contains the successful, nonempty reads before EOF or
-- a read failure. No reader may supply more than its current buffer.
def Legal (reads : List Bytes) : Prop :=
  ∀ chunk ∈ reads, 0 < chunk.length ∧ chunk.length ≤ 16384

inductive Operation where
  | read (chunk : Bytes)
  | header
  | body (event : Entry)
  deriving BEq

def record (offset : Nat) (chunk raw : Bytes) (text : Scalars) (tail : List Operation) :
    List Operation :=
  .read chunk :: if raw.isEmpty then tail else .body ⟨offset, raw, text⟩ :: tail

structure Result where
  output : Transcript
  offset : UInt64
  remaining : UInt64
  operations : List Operation

def run (offset remaining : UInt64) (carry : Bytes) : List Bytes → Option Result
  | [] => some ⟨⟨[], carry⟩, offset, remaining, []⟩
  | chunk :: rest =>
    if 0 < chunk.length ∧ chunk.length ≤ min remaining.toNat 16384 then
      let left := remaining - UInt64.ofNat chunk.length
      let input := carry ++ chunk
      let decoded := Utf8.decodePrefix (left == 0) input
      let after := offset + UInt64.ofNat decoded.consumed
      (run after left (input.drop decoded.consumed) rest).map fun tail =>
        { tail with
          output := prepend offset.toNat (input.take decoded.consumed) decoded.text tail.output
          operations := record offset.toNat chunk (input.take decoded.consumed)
            decoded.text tail.operations }
    else none

private theorem subtract_read (remaining : UInt64) (n : Nat) (fits : n ≤ remaining.toNat) :
    (remaining - UInt64.ofNat n).toNat = remaining.toNat - n := by
  have small : (UInt64.ofNat n).toNat = n := by
    rw [UInt64.toNat_ofNat', Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt fits remaining.toNat_lt)]
  rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by rwa [small])), small]

private theorem add_consumed (offset : UInt64) (n : Nat) (fits : offset.toNat + n < 2^64) :
    (offset + UInt64.ofNat n).toNat = offset.toNat + n := by
  rw [UInt64.toNat_add, UInt64.toNat_ofNat', Nat.mod_eq_of_lt (show n < 2^64 by omega),
    Nat.mod_eq_of_lt fits]

private theorem eof_agrees (left : UInt64) (rest : List Bytes) (missing : Nat)
    (account : left.toNat = rest.flatten.length + missing) (legal : Legal rest) :
    (left == 0) = ((missing == 0) && rest.isEmpty) := by
  apply Bool.eq_iff_iff.mpr
  have zero : left = 0 ↔ left.toNat = 0 := UInt64.toNat_inj.symm
  cases rest with
  | nil => simp [zero, account]
  | cons chunk tail =>
    have pos := (legal chunk (by simp)).1
    simp [zero, account, Nat.ne_of_gt pos]

-- Include pending bytes in the invariant. The loop has already read
-- them from the file but has not advanced the diagnostic offset yet.
theorem run_exact (reads : List Bytes) (missing : Nat) (offset remaining : UInt64)
    (carry : Bytes) (legal : Legal reads)
    (account : remaining.toNat = reads.flatten.length + missing)
    (fits : offset.toNat + carry.length + remaining.toNat < 2^64) :
    ∃ result, run offset remaining carry reads = some result ∧
      result.output = stream (missing == 0) offset.toNat carry reads ∧
      result.remaining.toNat = missing ∧
      result.offset.toNat + result.output.pending.length =
        offset.toNat + carry.length + reads.flatten.length := by
  induction reads generalizing offset remaining carry with
  | nil =>
    refine ⟨_, rfl, rfl, ?_, ?_⟩
    · simpa using account
    · simp
  | cons chunk rest ih =>
    have bounds := legal chunk (by simp)
    have tail : Legal rest := fun xs h => legal xs (List.mem_cons_of_mem _ h)
    rw [List.flatten_cons, List.length_append] at account ⊢
    have ok : 0 < chunk.length ∧ chunk.length ≤ min remaining.toNat 16384 := by omega
    let left := remaining - UInt64.ofNat chunk.length
    have rem : left.toNat = rest.flatten.length + missing := by
      rw [subtract_read _ _ (by omega)]
      omega
    have eof := eof_agrees left rest missing rem tail
    let input := carry ++ chunk
    let batch := part (left == 0) input
    let used := input.length - batch.pending.raw.length
    let after := offset + UInt64.ofNat used
    have sum : used + batch.pending.raw.length = carry.length + chunk.length := by
      obtain ⟨_, bytes, eq, _⟩ := part_covers (left == 0) input
      have size : input.length = bytes.length + batch.pending.raw.length :=
        (congrArg List.length eq).trans (List.length_append ..)
      rw [← List.length_append]
      exact Nat.sub_add_cancel (by omega)
    have add : after.toNat = offset.toNat + used := add_consumed _ _ (by omega)
    obtain ⟨last, called, same, missing_eq, total⟩ :=
      ih after left batch.pending.raw tail rem (by omega)
    rw [run, ite_eq_left ok]
    dsimp only
    rw [Utf8.retains_suffix, Utf8.decodePrefix_exact, Utf8.expected]
    rw [called, Option.map_some]
    refine ⟨_, rfl, ?_, missing_eq, ?_⟩
    · rw [same, add, stream]
      simp only [used, batch, input, eof, left]
    · simp only [prepend]
      split <;> change last.offset.toNat + last.output.pending.length = _ <;> omega

theorem from_start (reads : List Bytes) (missing : Nat) (retained : UInt64)
    (legal : Legal reads) (account : retained.toNat = reads.flatten.length + missing) :
    ∃ result, run 0 retained [] reads = some result ∧
      result.output = stream (missing == 0) 0 [] reads ∧
      result.remaining.toNat = missing ∧
      result.offset.toNat + result.output.pending.length + result.remaining.toNat =
        retained.toNat := by
  obtain ⟨r, ran, same, left, total⟩ :=
    run_exact reads missing 0 retained [] legal account (by simpa using retained.toNat_lt)
  exact ⟨r, ran, same, left, by rw [total, left, account]; simp⟩

end Loop
end HoiminOracle.BaselineOutput
