import HoiminOracle.CancellationPoolDrain

namespace HoiminOracle.CancellationPool

open CancellationGate (Stage)

-- Observe only at quiescent checkpoints. Queued tasks are paused in
-- setup. Attempts either finish at the checkpoint or pause before their
-- output join until the end. Cancellations always return immediately.
def outstanding (delay : Bool) : Stage → Bool
  | .queued => true
  | .attempted => delay
  | _ => false

-- Independently count insertions and returns, without inspecting task stages.
def account (delay published : Bool) (openIds : Nat → Bool) (a : Action) (i : Nat) : Bool :=
  match a with
  | .insert id => if i = id then true else openIds i
  | .spawn id => if i = id then delay && !published else openIds i
  | _ => openIds i

variable {s t : State} {a : Action}

theorem account_step (delay : Bool) (ok : step s a = some t) :
    account delay s.published (outstanding delay ∘ s.task) a = outstanding delay ∘ t.task := by
  funext i
  cases a <;> cases pub : s.published <;> simp [step, pub] at ok <;>
    obtain ⟨guard, rfl⟩ := ok <;> simp only [account, Function.comp_apply, update]
  all_goals split <;> simp_all [outstanding]

def nextFlag (published : Bool) : Action → Bool
  | .publish _ => true
  | _ => published

private theorem flag_step (h : step s a = some t) : nextFlag s.published a = t.published := by
  cases a <;> cases pub : s.published <;> simp [step, pub] at h <;>
    obtain ⟨_, rfl⟩ := h <;> simp [nextFlag]

def ledger (delay published : Bool) (openIds : Nat → Bool) : List Action → Nat → Bool
  | [] => openIds
  | a :: rest =>
    ledger delay (nextFlag published a) (account delay published openIds a) rest

theorem account_run (delay : Bool) {actions : List Action}
    (ok : run s actions = some t) :
    ledger delay s.published (outstanding delay ∘ s.task) actions =
      outstanding delay ∘ t.task := by
  induction actions generalizing s with
  | nil =>
    obtain rfl := Option.some.inj ok
    rfl
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    rw [ledger, account_step delay h, flag_step h]
    exact ih tail

theorem cancelled_stays {actions : List Action} (lock : s.locked)
    (ok : run s actions = some t) (i : Nat) (done : s.task i = .cancelled) :
    t.task i = .cancelled := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact done
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    apply ih (lock_step lock h) tail
    specialize lock i
    cases a <;> cases pub : s.published <;> simp [step, pub] at h <;>
      obtain ⟨guard, rfl⟩ := h <;> simp [update] <;> grind

-- Once published, no future checkpoint can add work. A delayed
-- output join for an already admitted task is still outstanding.
theorem shrinks (delay : Bool) {past actions : List Action}
    (before : run {} past = some s) (pub : s.published = true)
    (ok : run s actions = some t) (i : Nat) :
    (outstanding delay (t.task i) → outstanding delay (s.task i)) ∧
    (s.task i = .attempted → outstanding delay (t.task i) = delay) := by
  obtain ⟨_, ins, att⟩ := closed before pub ok i
  have stable := cancelled_stays (reachable before i).1 ok i
  cases x : s.task i <;> cases y : t.task i <;>
    simp [x, y, inserted, outstanding] at ins att stable ⊢

def checkpoints (width : Nat) (delay : Bool) (s : State) :
    List Action → Option (List (List Nat))
  | [] => some []
  | a :: rest => do
    let u ← step s a
    let ids := (List.range width).filter (outstanding delay ∘ u.task)
    return ids :: (← checkpoints width delay u rest)

-- Each emitted row reports exactly the tracked IDs that remain open
-- in the independent ledger after the corresponding nonempty prefix.
theorem checkpoint_mem {width : Nat} {delay : Bool} {rows : List (List Nat)}
    {actions : List Action} (ok : checkpoints width delay s actions = some rows)
    (n : Nat) (inRange : n < actions.length) (i : Nat) :
    ∃ row, rows[n]? = some row ∧ (i ∈ row ↔ i < width ∧
      ledger delay s.published (outstanding delay ∘ s.task) (actions.take (n + 1)) i) := by
  induction actions generalizing s rows n with
  | nil => simp at inRange
  | cons a rest ih =>
    cases h : step s a with
    | none => simp [checkpoints, h] at ok
    | some u =>
      cases tail : checkpoints width delay u rest with
      | none => simp [checkpoints, h, tail] at ok
      | some later =>
        simp [checkpoints, h, tail] at ok
        subst rows
        rw [List.take_succ_cons, ledger, account_step delay h, flag_step h]
        cases n with
        | zero => simp [ledger]
        | succ n => simpa using ih tail n (by simpa using inRange)

end HoiminOracle.CancellationPool
