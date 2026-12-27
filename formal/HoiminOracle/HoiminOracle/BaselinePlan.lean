import HoiminOracle.BaselineLoop

namespace HoiminOracle.BaselineOutput.Delivery

open Loop

attribute [local simp] List.filterMap_cons

def readChunk : Operation → Option Bytes
  | .read chunk => some chunk
  | _ => none

def body : Operation → Option Entry
  | .body event => some event
  | _ => none

def incoming (ops : List Operation) := (ops.filterMap readChunk).flatten
def consumed (ops : List Operation) := (ops.filterMap body).flatMap Entry.raw

-- The header precedes the first read even for a zero-byte file. A
-- missing suffix requires one further read attempt, which returns no data.
def plan (r : Result) : List Operation :=
  .header :: r.operations ++ (if r.remaining = 0 then [] else [.read []])

theorem projections (reads : List Bytes) (offset remaining : UInt64) (carry : Bytes)
    (r : Result) (ok : run offset remaining carry reads = some r) :
    r.operations.filterMap readChunk = reads ∧
    r.operations.filterMap body = r.output.events := by
  induction reads generalizing offset remaining carry r with
  | nil =>
    rw [run, Option.some.injEq] at ok
    subst r
    exact ⟨rfl, rfl⟩
  | cons chunk rest ih =>
    rw [run] at ok
    split at ok
    · obtain ⟨tail, called, rfl⟩ := Option.map_eq_some_iff.mp ok
      obtain ⟨readsEq, bodyEq⟩ := ih _ _ _ _ called
      simp only [record, prepend]
      split <;> simp [readChunk, body, readsEq, bodyEq]
    · contradiction

theorem plan_exact (reads : List Bytes) (missing : Nat) (retained : UInt64)
    (legal : Legal reads) (account : retained.toNat = reads.flatten.length + missing) :
    ∃ r, run 0 retained [] reads = some r ∧
      (plan r).filterMap readChunk = reads ++ (if missing = 0 then [] else [[]]) ∧
      (plan r).filterMap body = (stream (missing == 0) 0 [] reads).events ∧
      consumed (plan r) ++ r.output.pending = reads.flatten ∧
      r.offset.toNat + r.output.pending.length + missing = retained.toNat := by
  obtain ⟨r, ran, output, rem, total⟩ := from_start reads missing retained legal account
  obtain ⟨chunks, events⟩ := projections _ _ _ _ _ ran
  have eof : r.remaining = 0 ↔ missing = 0 := by rw [← rem]; exact UInt64.toNat_inj.symm
  have equal : (plan r).filterMap body = r.output.events := by
    unfold plan
    split <;> simp [body, events]
  refine ⟨r, ran, ?_, by rw [equal, output], ?_, by rwa [← rem]⟩
  · unfold plan
    split <;> simp_all [readChunk]
  · rw [consumed, equal, output]
    exact (stream_correct (missing == 0) 0 [] reads (by simp)).raw

-- The not-yet-acknowledged buffer is exact at each boundary. Reading
-- requires at most three carry bytes. A body removes only its own raw
-- prefix, even if the terminal rendering uses more or fewer characters.
inductive Buffered : Bytes → List Operation → Prop where
  | done (carry : Bytes) (small : carry.length ≤ 3) : Buffered carry []
  | header {ops} (tail : Buffered [] ops) : Buffered [] (.header :: ops)
  | read {carry chunk ops} (small : carry.length ≤ 3) (limit : chunk.length ≤ 16384)
      (tail : Buffered (carry ++ chunk) ops) : Buffered carry (.read chunk :: ops)
  | write {carry next ops} (e : Entry) (exactBytes : carry = e.raw ++ next)
      (bound : carry.length ≤ 16387) (small : next.length ≤ 3)
      (tail : Buffered next ops) : Buffered carry (.body e :: ops)

def finalRead (n : UInt64) : List Operation := if n = 0 then [] else [.read []]

theorem run_buffered (reads : List Bytes) (offset remaining : UInt64)
    (carry : Bytes) (r : Result) (ok : run offset remaining carry reads = some r)
    (small : carry.length ≤ 3) :
    Buffered carry (r.operations ++ finalRead r.remaining) := by
  induction reads generalizing offset remaining carry r with
  | nil =>
    rw [run, Option.some.injEq] at ok
    subst r
    simp only [List.nil_append, finalRead]
    split
    · exact .done _ small
    · exact .read small (by simp) (.done _ (by simpa))
  | cons chunk rest ih =>
    rw [run] at ok
    split at ok
    · rename_i within
      obtain ⟨tail, called, rfl⟩ := Option.map_eq_some_iff.mp ok
      let bytes := carry ++ chunk
      let eof := remaining - UInt64.ofNat chunk.length == 0
      let n := (Utf8.decodePrefix eof bytes).consumed
      have bound : (bytes.drop n).length ≤ 3 := by
        rw [show bytes.drop n = _ from Utf8.retains_suffix eof bytes]
        exact pending_bound _ (part_covers _ _).1
      have next := ih _ _ _ _ called bound
      simp only [record, List.cons_append]
      apply Buffered.read small (by omega)
      have eq := (List.take_append_drop n bytes).symm
      split
      · rename_i silent
        have nil : bytes.take n = [] := List.isEmpty_iff.mp silent
        rw [nil, List.nil_append] at eq
        change Buffered bytes _
        rw [eq]
        exact next
      · exact .write _ eq (by simp; omega) bound next
    · contradiction

theorem plan_buffered (reads : List Bytes) (retained : UInt64) (r : Result)
    (ok : run 0 retained [] reads = some r) : Buffered [] (plan r) :=
  .header (run_buffered _ _ _ _ _ ok (by simp))

theorem Buffered.bound (carry : Bytes) (ops : List Operation) (ok : Buffered carry ops) :
    carry.length ≤ 16387 ∧ (carry.length ≤ 3 ∨ ∃ e tail, ops = .body e :: tail) := by
  cases ok with
  | done | read => exact ⟨by omega, .inl (by assumption)⟩
  | header => simp
  | write => exact ⟨by assumption, .inr ⟨_, _, rfl⟩⟩

theorem Buffered.cut (before after : List Operation) (carry : Bytes)
    (ok : Buffered carry (before ++ after)) :
    ∃ pending, Buffered pending after ∧
      consumed before ++ pending = carry ++ incoming before := by
  induction before generalizing carry with
  | nil => exact ⟨carry, ok, by simp [incoming, consumed]⟩
  | cons first rest ih =>
    rw [List.cons_append] at ok
    cases ok with
    | header tail =>
      obtain ⟨pending, valid, eq⟩ := ih _ tail
      exact ⟨pending, valid, by simpa [consumed, incoming, body, readChunk] using eq⟩
    | read small max tail =>
      obtain ⟨pending, valid, eq⟩ := ih _ tail
      exact ⟨pending, valid, by
        simpa [consumed, incoming, body, readChunk, List.append_assoc] using eq⟩
    | write e bytes bound small tail =>
      obtain ⟨pending, valid, eq⟩ := ih _ tail
      refine ⟨pending, valid, ?_⟩
      rw [bytes]
      simp [consumed, incoming, body, readChunk, List.append_assoc] at eq ⊢
      exact eq

end HoiminOracle.BaselineOutput.Delivery
