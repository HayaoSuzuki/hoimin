import Std

namespace HoiminOracle.EnvironmentDisposal

-- One already-reserved ID after sealing worker admission. A registration
-- is revocable only with positive evidence that spawn was never attempted.
inductive Outcome where
  | removed | failed | unknown
  deriving Repr, DecidableEq

inductive State where
  | owed | registered | running | terminal (value : Outcome)
  deriving Repr, DecidableEq

inductive Input where
  | admit (quiet funded : Bool)
  | expiredBeforeSpawn | spawn | finish (value : Outcome) | dropWaiter | observe
  deriving Repr, DecidableEq

def step : State → Input → State
  | .owed, .admit true true => .registered
  | .registered, .expiredBeforeSpawn => .owed
  | .registered, .spawn => .running
  | .running, .finish result => .terminal result
  | s, _ => s

def run (s : State) (es : List Input) := es.foldl step s

def started : State → Nat
  | .running | .terminal _ => 1
  | _ => 0

def launches : State → List Input → Nat
  | _, [] => 0
  | s, e :: es => (if s = .registered ∧ e = .spawn then 1 else 0) + launches (step s e) es

theorem admission (quiet funded : Bool) :
    step .owed (.admit quiet funded) = .registered ↔ quiet ∧ funded := by
  cases quiet <;> cases funded <;> decide

theorem retry_requires_cutoff (e : Input) :
    step .registered e = .owed ↔ e = .expiredBeforeSpawn := by
  cases e <;> simp [step]

theorem waiter_independent (s : State) (es : List Input) :
    run s (.dropWaiter :: es) = run s es ∧ run s (.observe :: es) = run s es := by
  cases s <;> simp [run, step]

theorem stable (result : Outcome) (es : List Input) :
    run (.terminal result) es = .terminal result := by
  induction es with
  | nil => rfl
  | cons e es ih => exact ih

theorem accounting (s : State) (es : List Input) :
    started s + launches s es = started (run s es) := by
  induction es generalizing s with
  | nil => simp [run, launches]
  | cons e es ih =>
    have balance : started s + (if s = .registered ∧ e = .spawn then 1 else 0) =
        started (step s e) := by
      cases s <;> cases e <;> simp [step, started]
      rename_i q f
      cases q <;> cases f <;> rfl
    change started s + launches s (e :: es) = started (run (step s e) es)
    rw [launches, ← Nat.add_assoc, balance, ih]

theorem at_most_once (es : List Input) : launches .owed es ≤ 1 := by
  have h := accounting .owed es
  cases h' : run .owed es <;> simp [h', started] at h <;> omega

-- The per-ID observation is preserved when peers publish results.
def publish (pool : Nat → State) (id : Nat) (e : Input) (i : Nat) :=
  if i = id then step (pool i) e else pool i

theorem peer_unchanged (pool : Nat → State) (i j : Nat) (e : Input) (h : i ≠ j) :
    publish pool j e i = pool i := by simp [publish, h]

end HoiminOracle.EnvironmentDisposal
