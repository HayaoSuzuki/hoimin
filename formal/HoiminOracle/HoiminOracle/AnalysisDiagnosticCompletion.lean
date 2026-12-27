import HoiminOracle.AnalysisDiagnosticProofs
import HoiminOracle.CompletionRefinement

namespace HoiminOracle.AnalysisDiagnostics.Completions
open HoiminOracle.Completion (Journal Ledger Slot Result Represents Command run run_refines validate)

-- The slice starts immediately after consuming the analysis request. Its
-- end precedes allocation of the next analysis, read, verification or error.
-- Earlier IDs need not be completed, so the cursor can have gaps.
def closed : Stop → Slot
  | .failure => .done
  | .cancel | .deadline => .retired

structure Tracks (base : Nat) (i : Input) (s : State) (j : Journal) : Prop where
  next : j.next = base + s.issued i
  prior : ∀ n, n < s.acknowledged i → j.slot (base + n) = .done
  last : match s with
    | .warning k => j.slot (base + k) = .pending .output
    | .stopped k r => j.slot (base + k) = closed r
    | _ => True

theorem start (i : Input) (j : Journal) : Tracks j.next i .analyzing j :=
  ⟨rfl, fun _ h => False.elim (Nat.not_lt_zero _ h), trivial⟩

-- Spool validation can still fail after the effect ID has passed validation.
def expected : Reply → Result
  | .accepted | .invalid _ => .ok
  | .duplicate => .duplicate
  | .late => .retired

private theorem advance_expected (i : Input) (s : State) (k : Nat) :
    expected (advance i s k).reply = .ok := by
  unfold advance
  split <;> first | rfl | split <;> rfl

variable {base k n : Nat} {i : Input} {s : State} {j : Journal} {l : Ledger} {c : Change}

theorem ack_agreement (valid : Represents l j) (h : Tracks base i s j)
    (ran : step i s (.ack n) = some c) :
    l.classify (base + n) (.success .output) = expected c.reply := by
  rw [valid.classify]
  have last := h.last
  cases s with
  | analyzing => contradiction
  | warning k =>
    simp only [step] at ran
    split at ran
    · rename_i earlier
      cases ran
      rw [Journal.classify, h.prior n earlier]
      rfl
    · split at ran
      · rename_i eq
        subst n
        cases ran
        rw [advance_expected, Journal.classify, last]
        rfl
      · contradiction
  | released r =>
    simp only [step] at ran
    split at ran
    · rename_i earlier
      cases ran
      rw [Journal.classify, h.prior n earlier]
      rfl
    · contradiction
  | stopped k r =>
    by_cases earlier : n < k
    · simp [step, earlier, Nat.le_of_lt earlier] at ran
      subst c
      rw [Journal.classify, h.prior n earlier]
      rfl
    by_cases later : n > k
    · simp [step, later] at ran
    have eq : n = k := by omega
    subst n
    rw [Journal.classify, last]
    cases r <;> simp [step] at ran <;> subst c <;> rfl

abbrev Ops := List (Command × Result)

def emit (c : Change) : Ops :=
  match c.emitted with
  | some _ => [(.issue .output, .issued)]
  | none => []

-- Only successful transitions return a state to the caller. On an error
-- the next probe starts over from the original snapshot.
def ops (base : Nat) (i : Input) (s : State) (e : Event) (c : Change) : Ops :=
  if c.reply = .accepted then
    match e with
    | .finish => emit c
    | .ack m => (.complete (base + m) (.success .output), .ok) :: emit c
    | .stop .failure =>
      [(.complete (base + s.acknowledged i) .failure, .ok), (.retire, .retiredAll)]
    | .stop _ => [(.retire, .retiredAll)]
  else []

def Agrees (base : Nat) (i : Input) (j : Journal) (commands : Ops) (dest : State) : Prop :=
  let result := run Journal.step j (commands.map Prod.fst)
  result.2 = commands.map Prod.snd ∧ Tracks base i dest result.1

private theorem advance_agrees (room : base + i.diagnostics.length ≤ HoiminOracle.Completion.limit)
    (next : j.next = base + k) (prior : ∀ n, n < k → j.slot (base + n) = .done)
    (bound : k ≤ i.diagnostics.length) (ok : (advance i s k).reply = .accepted) :
    Agrees base i j (emit (advance i s k)) (advance i s k).state := by
  unfold advance at ok ⊢
  split at ok
  · rename_i msg present
    obtain ⟨lt, _⟩ := List.getElem?_eq_some_iff.mp present
    have free : j.next ≠ HoiminOracle.Completion.limit := by omega
    simp only [emit, Agrees, List.map, run, Journal.step, ite_eq_right free]
    refine ⟨trivial, ?_, ?_, ?_⟩
    · simp [State.issued, Journal.issue, next, Nat.add_assoc]
    · intro n hn
      change n < k at hn
      simp [Journal.issue, next, Nat.ne_of_lt hn, prior n hn]
    · simp [Journal.issue, next]
  · rename_i absent
    have eq := Nat.le_antisymm bound (List.getElem?_eq_none_iff.mp absent)
    split at ok
    · subst k
      exact ⟨rfl, next, prior, trivial⟩
    · contradiction

private theorem finish_prefix (h : Tracks base i (.warning k) j) :
    ∀ n, n < k + 1 → (j.finish (base + k)).slot (base + n) = .done := by
  intro n hn
  by_cases eq : n = k
  · simp [Journal.finish, eq]
  · have earlier : n < k := by omega
    simp [Journal.finish, eq, h.prior n earlier]

private theorem ack_agrees (h : Tracks base i (.warning k) j)
    (room : base + i.diagnostics.length ≤ HoiminOracle.Completion.limit)
    (bound : k < i.diagnostics.length) (ok : (advance i (.warning k) (k+1)).reply = .accepted) :
    let dest := advance i (.warning k) (k+1)
    Agrees base i j ((.complete (base + k) (.success .output), .ok) :: emit dest) dest.state := by
  have current : j.slot (base + k) = .pending .output := h.last
  have rest := advance_agrees room (k := k+1) (j := j.finish (base+k))
    h.next (finish_prefix h) bound ok
  simpa only [Agrees, List.map, run, Journal.step, Journal.classify, current, validate,
    ite_true, List.cons.injEq, true_and] using rest

private theorem stop_agrees (h : Tracks base i (.warning k) j) (r : Stop) :
    let dest := State.stopped k r
    Agrees base i j (ops base i (.warning k) (.stop r) ⟨dest, .accepted, none⟩) dest := by
  have current : j.slot (base + k) = .pending .output := h.last
  cases r <;>
    simp only [Agrees, ops, State.acknowledged, ite_true, List.map, run, Journal.step,
      Journal.classify, current, validate] <;>
    refine ⟨trivial, h.next, ?_, ?_⟩
  all_goals
    first
    | intro m hm
      change m < k at hm
      simp [Journal.retire, Journal.finish, Nat.ne_of_lt hm, h.prior m hm, Slot.retire]
    | simp [Journal.retire, Journal.finish, current, Slot.retire, closed]

private theorem step_agrees {e : Event} (h : Tracks base i s j)
    (room : base + i.diagnostics.length ≤ HoiminOracle.Completion.limit)
    (bound : s.valid i) (ran : step i s e = some c) :
    Agrees base i j (ops base i s e c) c.state := by
  by_cases accepted : c.reply = .accepted
  · unfold step at ran
    split at ran
    · cases ran
      rw [ops, ite_eq_left accepted]
      exact advance_agrees room (k := 0) h.next h.prior (Nat.zero_le _) accepted
    · split at ran
      · cases ran
        contradiction
      · split at ran
        · rename_i eq
          subst eq
          cases ran
          rw [ops, ite_eq_left accepted]
          exact ack_agrees h room bound accepted
        · contradiction
    · cases ran
      exact stop_agrees h _
    all_goals
      repeat' split at ran
      all_goals cases ran <;> contradiction
  · rw [ops.eq_def, ite_eq_right accepted, (refused_unchanged ran accepted).1]
    exact ⟨rfl, h⟩

-- Every enabled probe from a reachable state preserves the relation and
-- every committed ledger operation produces the expected result.
theorem simulate_step {sent acks : List Nat} {e : Event}
    (path : Reached i s sent acks) (ran : step i s e = some c)
    (room : base + i.diagnostics.length ≤ HoiminOracle.Completion.limit)
    (valid : Represents l j) (h : Tracks base i s j) :
    let commands := ops base i s e c
    let compact := run Ledger.step l (commands.map Prod.fst)
    let full := run Journal.step j (commands.map Prod.fst)
    Represents compact.1 full.1 ∧ Tracks base i c.state full.1 ∧
    compact.2 = commands.map Prod.snd := by
  have agreement := step_agrees h room path.invariant.1 ran
  obtain ⟨rep, replies⟩ := run_refines ((ops base i s e c).map Prod.fst) valid
  exact ⟨rep, agreement.2, replies.trans agreement.1⟩


-- A delayed baseline callback can arrive between any two warnings. It
-- may close gaps in the compact ledger without changing the warning IDs.
theorem earlier_output {id : Nat} (older : id < base)
    (valid : Represents l j) (h : Tracks base i s j)
    (live : j.slot id = .pending .output) :
    l.step (.complete id (.success .output)) = (l.finish id, .ok) ∧
    Represents (l.finish id) (j.finish id) ∧ Tracks base i s (j.finish id) := by
  have ok : j.classify id (.success .output) = .ok := by
    rw [Journal.classify, live]
    rfl
  have different (m : Nat) : base + m ≠ id := by omega
  refine ⟨?_, valid.finish ok, h.next, ?_, ?_⟩
  · simp [Ledger.step, valid.classify, ok]
  · intro m hm
    simp [Journal.finish, different, h.prior m hm]
  · have last := h.last
    cases s <;> simp [Journal.finish, different] at last ⊢ <;> exact last


end HoiminOracle.AnalysisDiagnostics.Completions
