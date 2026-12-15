import HoiminOracle.WorkerSettlementRecovery

namespace HoiminOracle.WorkerSettlement.Recovery

variable {session : Bool} {m t : Mode} {e : Input} {es : List Input}

theorem outputs_rank (session reissued : Bool) (n : Nat) :
    rank session (outputs reissued n) = n + (if session then 5 else 4) := by
  cases n <;> cases reissued <;> cases session <;> rfl

theorem decrease (ok : step session m e = some t) :
    rank session t + 1 ≤ rank session m + (if retry m e then 1 else 0) := by
  cases m
  case' diagnostic r => cases r
  case' cleanup broken => cases broken
  case' cleanupDiagnostic broken _ => cases broken
  all_goals cases e <;> simp [step] at ok
  all_goals subst t
  all_goals try rw [outputs_rank]
  all_goals cases session <;> simp [rank, retry, afterCleanup] <;> omega

theorem bound (ok : run session m es = some t) :
    es.length + rank session t ≤ rank session m + retries session m es := by
  induction es generalizing m with
  | nil => cases ok; simp [retries]
  | cons e es ih =>
    cases ran : step session m e with
    | none => simp [run, ran] at ok
    | some b =>
      have first := decrease ran
      have rest := ih (m := b) (by simpa [run, ran] using ok)
      simp [retries, ran]
      omega

theorem terminal (session : Bool) (m : Mode) :
    step session m .ack = none ↔ m = .done := by
  cases m <;> simp [step]

theorem drained (ok : run session m es = some t)
    (full : rank session m + retries session m es ≤ es.length) : t = .done := by
  have zero : rank session t = 0 := by have := bound ok; omega
  cases t <;> simp [rank] at zero ⊢ <;> (repeat' split at zero) <;> omega


-- The ordinal ignores payloads. All post-drain requests consume their
-- stage even on failure, including a diagnostic about cleanup itself.
def Mode.ordinal : Mode → Nat
  | .drain .. => 6
  | .diagnostic _ => 5
  | .cleanup _ => 4
  | .cleanupDiagnostic .. => 3
  | .report _ => 2
  | .closeSession => 1
  | .done => 0

private theorem ordered (ok : step session m e = some t) :
    t.ordinal ≤ m.ordinal ∧ (m.ordinal < 6 → t.ordinal < m.ordinal) := by
  cases m
  case' drain n _ => cases n
  case' cleanup b => cases b
  case' cleanupDiagnostic b _ => cases b
  all_goals cases e <;> simp [step] at ok
  all_goals subst t; cases session <;> simp [Mode.ordinal, outputs, afterCleanup]

theorem monotone (ok : run session m es = some t) : t.ordinal ≤ m.ordinal := by
  induction es generalizing m with
  | nil => cases ok; exact Nat.le_refl _
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨_, first, rest⟩ := ok
    exact Nat.le_trans (ih rest) (ordered first).1

theorem once {u : Mode} (first : step session m e = some t)
    (postDrain : m.ordinal < 6) (rest : run session t es = some u) :
    u.ordinal < m.ordinal :=
  Nat.lt_of_le_of_lt (monotone rest) ((ordered first).2 postDrain)

-- A delivery failure suppresses the final report and session close,
-- even if cleanup also fails and needs its own diagnostic.
def Suppressed : Mode → Prop
  | .diagnostic .delivery | .cleanup true | .cleanupDiagnostic true _ | .done => True
  | _ => False

private theorem suppress_step (ok : step session m e = some t)
    (broken : Suppressed m ∨ e = .delivery) : Suppressed t := by
  cases m
  case' diagnostic r => cases r
  case' cleanup b => cases b
  case' cleanupDiagnostic b _ => cases b
  all_goals cases e <;> simp [step, Suppressed] at ok broken
  all_goals subst t; trivial

theorem suppressed {u : Mode} (first : step session m .delivery = some t)
    (rest : run session t es = some u) :
    Suppressed u ∧ (∀ issue, u ≠ .report issue) ∧ u ≠ .closeSession := by
  have keep : ∀ a, Suppressed a → run session a es = some u → Suppressed u := by
    clear rest
    induction es with
    | nil => intro a broken ran; cases ran; exact broken
    | cons e es ih =>
      intro a broken ran
      simp only [run, Option.bind_eq_some_iff] at ran
      obtain ⟨b, ok, tail⟩ := ran
      exact ih b (suppress_step ok (.inl broken)) tail
  have h := keep t (suppress_step first (.inr rfl)) rest
  exact ⟨h, fun _ eq => by subst u; contradiction, fun eq => by subst u; contradiction⟩

theorem no_more_retries (ok : run session m es = some t) (postDrain : m.ordinal < 6) :
    retries session m es = 0 := by
  induction es generalizing m with
  | nil => rfl
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    have tail := ih rest (Nat.lt_of_le_of_lt (ordered first).1 postDrain)
    have no : retry m e = false := by
      cases m <;> first | rfl | simp [Mode.ordinal] at postDrain
    simp [retries, no, first, tail]

end HoiminOracle.WorkerSettlement.Recovery
