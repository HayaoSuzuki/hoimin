import HoiminOracle.CompletionLedger

namespace HoiminOracle.Completion

def Slot.work : Slot → Option Work
  | .pending w => some w
  | _ => none

def Slot.consumed : Slot → Prop
  | .done | .retired => True
  | _ => False

structure Represents (s : Ledger) (j : Journal) : Prop where
  next : j.next = s.next
  bound : s.next ≤ limit
  canonical : s.cursor.Canonical s.next
  range : ∀ n, j.slot n = .unknown ↔ s.next ≤ n
  pending : ∀ n, s.pending n = (j.slot n).work
  retired : ∀ n, s.retired n = true ↔ j.slot n = .retired
  consumed : ∀ n, s.cursor.consumed n ↔ (j.slot n).consumed

namespace Represents

-- A compact initial state for testing allocation near the u64 limit.
-- All IDs strictly below first have completed successfully.
theorem seed {first : Nat} (pos : 0 < first) (bounded : first ≤ limit) :
    Represents (Ledger.seed first) (Journal.seed first) := by
  refine ⟨rfl, bounded, ?_, ?_, ?_, ?_, ?_⟩
  · simp [Ledger.seed, Cursor.Canonical]
    omega
  all_goals
    intro n
    by_cases lt : n < first <;>
      simp [Ledger.seed, Journal.seed, Cursor.consumed, Slot.consumed, Slot.work, lt] <;>
      omega

theorem start : Represents Ledger.start Journal.start := seed (by decide) (by decide)

variable {s : Ledger} {j : Journal} (h : Represents s j)
include h

theorem issue (w : Work) (room : s.next < limit) :
    Represents (s.issue w) (j.issue w) := by
  refine ⟨congrArg Nat.succ h.next, room, ?_, ?_, ?_, ?_, ?_⟩
  · refine ⟨Nat.lt_succ_of_lt h.canonical.1, fun n hn => ?_⟩
    have bounds := h.canonical.2 n hn
    exact ⟨bounds.1, Nat.lt_succ_of_lt bounds.2⟩
  · intro n
    simp only [Journal.issue, Ledger.issue, h.next]
    split
    · simp
      omega
    · rw [h.range]
      omega
  all_goals
    intro n
    simp only [Ledger.issue, Journal.issue, h.next]
    by_cases eq : n = s.next
    · have fresh := (h.range n).mpr (by omega)
      simp [eq.symm, h.retired, h.consumed, fresh, Slot.work, Slot.consumed]
    · simp [eq, h.pending, h.retired, h.consumed]

theorem classify (id : Nat) (reply : Reply) :
    s.classify id reply = j.classify id reply := by
  have done := h.consumed id
  have gone := h.retired id
  have range := h.range id
  unfold Ledger.classify Journal.classify
  rw [h.pending]
  cases hs : j.slot id <;>
    simp [hs, Slot.consumed, Slot.work, Cursor.consumed] at done gone range ⊢ <;>
    grind

theorem finish {id : Nat} {r : Reply} (ok : j.classify id r = .ok) :
    Represents (s.finish id) (j.finish id) := by
  have live : ∃ w, j.slot id = .pending w := by
    unfold Journal.classify at ok
    split at ok <;> first | contradiction | exact ⟨_, by assumption⟩
  obtain ⟨w, hw⟩ := live
  have openId : ¬s.cursor.consumed id := by simp [h.consumed, hw, Slot.consumed]
  have issued : id < s.next := Nat.lt_of_not_ge fun ge => by
    have := (h.range id).mpr ge
    simp [hw] at this
  refine ⟨h.next, h.bound, Cursor.insert_canonical h.canonical openId issued, ?_, ?_, ?_, ?_⟩
  all_goals
    intro n
    simp only [Ledger.finish, Journal.finish]
    by_cases eq : n = id
    · subst n
      simp [hw, h.retired, Slot.work, Slot.consumed, Cursor.insert_consumed, issued]
    · simp [eq, h.range, h.pending, h.retired, Cursor.insert_consumed, h.consumed]

theorem retire : Represents s.retire j.retire := by
  have pos : 0 < s.next := Nat.zero_lt_of_lt h.canonical.1
  refine ⟨h.next, h.bound, ?_, ?_, ?_, ?_, ?_⟩
  · simp [Ledger.retire, Cursor.Canonical]
    omega
  all_goals
    intro n
    have range := h.range n
    simp only [Journal.retire, Ledger.retire, h.pending, Bool.or_eq_true, h.retired]
    cases hs : j.slot n <;>
      simp [hs, Slot.retire, Slot.work, Cursor.consumed, Slot.consumed] at range ⊢ <;>
      omega

theorem floor_exact (n : Nat) :
    n ≤ s.cursor.floor ↔ ∀ id, id ≤ n → (j.slot id).consumed := by
  rw [← Cursor.prefix_iff h.canonical]
  simp only [h.consumed]

theorem gap_exact (id : Nat) :
    s.cursor.gaps id = true ↔ s.cursor.floor < id ∧ (j.slot id).consumed := by
  rw [← h.consumed]
  exact ⟨fun gap => ⟨Nat.lt_of_succ_lt (h.canonical.2 _ gap).1, .inr gap⟩,
    fun ⟨above, done⟩ => done.resolve_left (Nat.not_le_of_gt above)⟩

theorem step (cmd : Command) :
    Represents (s.step cmd).1 (j.step cmd).1 ∧ (s.step cmd).2 = (j.step cmd).2 := by
  cases cmd with
  | issue w =>
    by_cases room : s.next < limit
    · simp [Journal.step, Ledger.step, h.next, room, Nat.ne_of_lt room, h.issue w room]
    · have full := Nat.le_antisymm h.bound (Nat.le_of_not_lt room)
      simp [Journal.step, Ledger.step, h.next, full, h]
  | complete id reply =>
    simp only [Journal.step, Ledger.step, h.classify]
    split
    · exact ⟨h.finish (by assumption), trivial⟩
    · exact ⟨h, trivial⟩
  | retire => exact ⟨h.retire, rfl⟩

end Represents

def run {α : Type} (step : α → Command → α × Result) (s : α) : List Command → α × List Result
  | [] => (s, [])
  | cmd :: rest =>
    let (next, result) := step s cmd
    let (last, results) := run step next rest
    (last, result :: results)

theorem run_refines (commands : List Command) {s : Ledger} {j : Journal}
    (h : Represents s j) :
    Represents (run Ledger.step s commands).1 (run Journal.step j commands).1 ∧
    (run Ledger.step s commands).2 = (run Journal.step j commands).2 := by
  induction commands generalizing s j with
  | nil => exact ⟨h, rfl⟩
  | cons cmd rest ih =>
    obtain ⟨next, reply⟩ := h.step cmd
    obtain ⟨last, replies⟩ := ih next
    exact ⟨last, congr (congrArg List.cons reply) replies⟩

theorem history (commands : List Command) :
    Represents (run Ledger.step .start commands).1 (run Journal.step .start commands).1 ∧
    (run Ledger.step .start commands).2 = (run Journal.step .start commands).2 :=
  run_refines commands Represents.start

end HoiminOracle.Completion
