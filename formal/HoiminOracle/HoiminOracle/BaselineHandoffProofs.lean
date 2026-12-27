import HoiminOracle.BaselineHandoff

namespace HoiminOracle.BaselineOutput.Handoff

open HoiminOracle.ProcessOutput Loop

-- A nonempty read is internal. The final unsatisfied read is the
-- point where the shell attempts the single read-error warning.
def notice : Operation → Option Notice
  | .read [] => some .warning
  | .read _ => none
  | .header => some .header
  | .body e => some (.body e)

private theorem loop_notices (reads : List Bytes) (offset remaining : UInt64)
    (carry : Bytes) (r : Result) (ok : run offset remaining carry reads = some r) :
    r.operations.filterMap notice = r.output.events.map Notice.body := by
  induction reads generalizing offset remaining carry r with
  | nil =>
    rw [run, Option.some.injEq] at ok
    subst r
    rfl
  | cons chunk rest ih =>
    rw [run] at ok
    split at ok
    · rename_i legal
      obtain ⟨tail, called, rfl⟩ := Option.map_eq_some_iff.mp ok
      have next := ih _ _ _ _ called
      have hidden : notice (.read chunk) = none := by
        cases chunk with
        | nil => simp at legal
        | cons => rfl
      simp only [record, prepend, List.filterMap_cons, hidden]
      split <;> simp [next, notice]
    · contradiction

theorem diagnostics_plan (term : Termination) (failed : term ≠ .exitSuccess)
    (reads : List Bytes) (retained : UInt64) (r : Result)
    (ok : run 0 retained [] reads = some r) :
    diagnostics term (some r) = (Delivery.plan r).filterMap notice := by
  have eq := loop_notices _ _ _ _ _ ok
  simp only [diagnostics, ite_eq_right failed, Delivery.plan, List.filterMap_cons,
    List.filterMap_append, eq]
  split <;> simp [notice]

theorem visible_prefix (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (ns : List Notice) :
    let t := dispatch output outcome index ns
    t.stderr <+: t.settled ∧ t.settled <+: ns ∧ t.settled.length ≤ t.stderr.length + 1 := by
  refine ⟨List.prefix_append .., ?_, ?_⟩
  · induction ns generalizing index with
    | nil => cases output <;> exact List.prefix_refl _
    | cons n ns ih =>
      rw [dispatch]
      split
      · obtain ⟨extra, eq⟩ := ih (index + 1)
        exact ⟨extra, congrArg (n :: ·) eq⟩
      all_goals cases output <;> simp [primary, Trace.push, Trace.settled]
  · simp only [Trace.settled, List.length_append]
    cases (dispatch output outcome index ns).lateDiagnostic <;> simp

theorem reply_source (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (ns : List Notice) (requestId : Nat) :
    let t := dispatch output outcome index ns
    t.ack requestId = some requestId →
      t.stdout = true ∧ (output = .ok ∨ output = .expire) ∧ t.quiescent = true := by
  induction ns generalizing index with
  | nil => cases output <;> simp [dispatch, primary, Trace.ack, Trace.quiescent]
  | cons n ns ih =>
    rw [dispatch]
    split
    · exact ih (index + 1)
    all_goals cases output <;> simp [primary, Trace.push, Trace.ack, Trace.quiescent]

-- Diagnostic I/O failures can truncate stderr but never supply the
-- acknowledgement, and cannot prevent a healthy primary attempt.
def Ordinary : Attempt → Prop
  | .ok | .writeError | .flushError => True
  | _ => False

theorem independent_reply (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (ns : List Notice) (ordinary : ∀ i, Ordinary (outcome i)) :
    let t := dispatch output outcome index ns
    t.reply = (primary output).reply ∧ t.stdout = (primary output).stdout ∧
      t.lateOutput = (primary output).lateOutput ∧ t.expired = (primary output).expired := by
  induction ns generalizing index with
  | nil => exact ⟨rfl, rfl, rfl, rfl⟩
  | cons n ns ih =>
    have h := ordinary index
    rw [dispatch]
    split
    · exact ih (index + 1)
    · exact ⟨rfl, rfl, rfl, rfl⟩
    · exact ⟨rfl, rfl, rfl, rfl⟩
    all_goals simp_all [Ordinary]

def WritesLine : Attempt → Prop
  | .ok | .flushError | .expire | .dropWrite | .dropFlush => True
  | .writeError | .panic => False

-- The last diagnostic appears exactly when every earlier operation
-- succeeded and the last writer eventually accepted the line.
theorem last_visible (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (earlier : List Notice) (last : Notice) :
    (dispatch output outcome index (earlier ++ [last])).settled = earlier ++ [last] ↔
      (∀ k < earlier.length, outcome (index + k) = .ok) ∧
        WritesLine (outcome (index + earlier.length)) := by
  induction earlier generalizing index with
  | nil =>
    cases h : outcome index <;> cases output <;>
      simp [dispatch, primary, h, WritesLine, Trace.settled, Trace.push]
  | cons n ns ih =>
    have shift : (∀ k < (n :: ns).length, outcome (index + k) = .ok) ↔
        outcome index = .ok ∧ ∀ k < ns.length, outcome (index + 1 + k) = .ok := by
      constructor
      · intro all
        exact ⟨by simpa using all 0 (by simp), fun k h =>
          by simpa [Nat.add_assoc, Nat.add_comm 1] using all (k + 1) (by simpa)⟩
      · rintro ⟨first, rest⟩ (_ | k) h
        · exact first
        · simpa [Nat.add_assoc, Nat.add_comm 1] using rest k (by simpa using h)
    rw [shift, List.cons_append, dispatch]
    have ne : ns ++ [last] ≠ [] := by simp
    split
    · rename_i ok
      have eq := ih (index + 1)
      simpa [Trace.settled, Trace.push, ok, Nat.add_assoc, Nat.add_comm 1] using eq
    all_goals cases output <;> simp [Trace.settled, Trace.push, primary, *]

theorem no_late_ack (output : Attempt) (outcome : Nat → Attempt) (index : Nat)
    (ns : List Notice) :
    let t := dispatch output outcome index ns
    t.lateDiagnostic.isSome = true ∨ t.lateOutput = true →
      t.reply = .dropped ∧ t.stdout = false ∧
      ¬ (t.lateDiagnostic.isSome = true ∧ t.lateOutput = true) := by
  induction ns generalizing index with
  | nil => cases output <;> simp [dispatch, primary]
  | cons n ns ih =>
    rw [dispatch]
    split
    · exact ih (index + 1)
    all_goals cases output <;> simp [primary, Trace.push]

end HoiminOracle.BaselineOutput.Handoff
