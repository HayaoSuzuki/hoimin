import Std

namespace HoiminOracle.EnvironmentDisposal

-- One already-reserved ID after sealing worker admission. A registration
-- is revocable only with positive evidence that spawn was never attempted.
inductive Termination where
  | exit (code : Int) | timeout | cancelled | outOfMemory | processLimit
  deriving Repr, DecidableEq

structure Outcome where
  termination : Termination
  complete : Bool
  deriving Repr, DecidableEq

inductive Issue where
  | deferred | awaitingReceipt | failed (code : Int) | unconfirmed (evidence : Outcome)
  deriving Repr, DecidableEq

inductive State where
  | owed | registered | running | terminal (value : Outcome)
  deriving Repr, DecidableEq

def observe : State → Option Issue
  | .owed => some .deferred
  | .registered | .running => some .awaitingReceipt
  | .terminal ⟨.exit n, true⟩ => if n == 0 then none else some (.failed n)
  | .terminal o => some (.unconfirmed o)

example : observe (.terminal ⟨.timeout, true⟩) =
    some (.unconfirmed ⟨.timeout, true⟩) := by decide

-- The empty issue set certifies a successful exit with complete output.
-- Every other terminal observation retains enough evidence to reconstruct it.
def recover : Option Issue → Option Outcome
  | none => some ⟨.exit 0, true⟩
  | some (.failed n) => some ⟨.exit n, true⟩
  | some (.unconfirmed o) => some o
  | _ => none

theorem lossless (o : Outcome) : recover (observe (.terminal o)) = some o := by
  rcases o with ⟨t, c⟩
  cases c <;> cases t <;> simp [observe, recover]
  split <;> simp_all

theorem distinct_evidence (a b : Outcome)
    (h : observe (.terminal a) = observe (.terminal b)) : a = b := by
  simpa only [lossless, Option.some.injEq] using congrArg recover h

theorem clean_iff (o : Outcome) :
    observe (.terminal o) = none ↔ o = ⟨.exit 0, true⟩ := by
  constructor
  · exact fun h => distinct_evidence o ⟨.exit 0, true⟩ h
  · rintro rfl
    rfl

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

theorem publications_commute (pool : Nat → State) (i j : Nat) (a b : Input) (h : i ≠ j) :
    publish (publish pool i a) j b = publish (publish pool j b) i a := by
  funext k
  by_cases hi : k = i
  · subst k
    simp [publish, h]
  · simp [publish, hi]

theorem retained_evidence (o : Outcome) (es : List Input) :
    recover (observe (run (.terminal o) es)) = some o := by
  rw [stable, lossless]

inductive Origin where
  | baseline | mutant
  deriving DecidableEq

inductive Hook where
  | create | reset | destroy
  deriving DecidableEq

inductive Purpose where
  | test (origin : Origin) | hook (phase : Hook)
  deriving DecidableEq

inductive Output where
  | complete | closeTimeout | failed
  deriving DecidableEq

-- None means that the caller receives a supervision error, without a
-- process receipt. This models a known termination and a separate pipe join.
def combine (p : Purpose) (t : Termination) : Output → Option Outcome
  | .complete => some ⟨t, true⟩
  | .failed => none
  | .closeTimeout => match p with
    | .test .baseline => none
    | .test .mutant | .hook _ => some ⟨t, false⟩

def purpose (_origin : Origin) (phase : Hook) : Purpose := .hook phase

example : combine (purpose .baseline .destroy) (.exit 75) .closeTimeout =
    some ⟨.exit 75, false⟩ := by decide

theorem origin_independent (a b : Origin) (phase : Hook) (t : Termination) (o : Output) :
    combine (purpose a phase) t o = combine (purpose b phase) t o := by rfl

theorem hook_lossless (a : Origin) (phase : Hook) (t : Termination) (c : Bool) :
    (combine (purpose a phase) t (if c then .complete else .closeTimeout)).bind
      (fun o => recover (observe (.terminal o))) = some ⟨t, c⟩ := by
  cases c <;> simp [combine, purpose, lossless]

theorem definite_error (a : Origin) (phase : Hook) (t : Termination) :
    combine (purpose a phase) t .failed = none := by rfl

-- Ownership passes to the outer reporter only when the inner path had
-- no receipt. A failed delivery keeps the details in the returned error.
inductive Route where
  | silent | inner | outer | retained
  deriving DecidableEq

def route (pending receipt delivered : Bool) : Route :=
  if !pending then .silent else if receipt then .inner
  else if delivered then .outer else .retained

theorem fallback_iff (p r d : Bool) :
    route p r d = .outer ↔ p ∧ ¬r ∧ d := by
  cases p <;> cases r <;> cases d <;> decide

theorem never_silent (r d : Bool) : route true r d ≠ .silent := by
  cases r <;> cases d <;> decide

theorem no_duplicate (r d : Bool) :
    route true true d = .inner ∧ route false r d = .silent := by
  constructor <;> rfl

end HoiminOracle.EnvironmentDisposal
