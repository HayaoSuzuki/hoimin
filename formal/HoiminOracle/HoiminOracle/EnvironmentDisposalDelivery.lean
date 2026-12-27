import Std

/-! A diagnostic batch has one dispatch and one matching acknowledgement.
Routing needs only the receipt and delivery result, independent of how a
worker acquired its destroy command. -/

namespace HoiminOracle.EnvironmentDisposal

-- One immutable batch, from its first dispatch until finalization.
-- The payload stands for the complete rendered list of IDs and outcomes.
inductive Delivery where
  | pending (payload : String)
  | awaiting (id : Nat) (payload : String)
  | acknowledged
  deriving DecidableEq

inductive Notice where
  | send (id : Nat)
  | ack (id : Nat)
  | noReceipt
  deriving DecidableEq

def accept : Delivery → Notice → Delivery
  | .pending p, .send i => .awaiting i p
  | .awaiting i p, .ack j => if i = j then .acknowledged else .awaiting i p
  | s, _ => s

def held : Delivery → Option String
  | .pending p | .awaiting _ p => some p
  | .acknowledged => none

theorem release_iff (s : Delivery) (e : Notice) :
    held (accept s e) ≠ held s ↔
      ∃ i p, s = .awaiting i p ∧ e = .ack i := by
  cases s <;> cases e <;> simp [accept, held]
  rename_i i p j
  by_cases h : i = j <;> simp [h, Ne.symm]

def startsWrite : Delivery → Notice → Nat
  | .pending _, .send _ => 1
  | _, _ => 0

def attempts : Delivery → List Notice → Nat
  | _, [] => 0
  | s, e :: es =>
    startsWrite s e +
      attempts (accept s e) es

def available : Delivery → Nat
  | .pending _ => 1
  | _ => 0

theorem attempt_balance (s : Delivery) (es : List Notice) :
    attempts s es + available (es.foldl accept s) = available s := by
  induction es generalizing s with
  | nil => simp [attempts]
  | cons e es ih =>
    rw [attempts, List.foldl_cons, Nat.add_assoc, ih]
    cases s <;> cases e <;> try rfl
    simp only [accept]
    split <;> rfl

theorem no_retry (p : String) (es : List Notice) :
    attempts (.pending p) es ≤ 1 := by
  have h := attempt_balance (.pending p) es
  simp [available] at h
  omega

theorem retain_until_matching (i : Nat) (p : String) (es : List Notice)
    (h : Notice.ack i ∉ es) : es.foldl accept (.awaiting i p) = .awaiting i p := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    simp only [List.mem_cons, not_or] at h
    have he : accept (.awaiting i p) e = .awaiting i p := by
      cases e <;> simp_all [accept]
    rw [List.foldl_cons, he, ih h.2]

theorem acknowledged_stable (es : List Notice) :
    es.foldl accept .acknowledged = .acknowledged := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> exact ih

inductive Response where
  | success | writeError | flushError | dropped | unrelated
  deriving DecidableEq

def reply (i : Nat) : Response → Notice
  | .success => .ack i
  | .unrelated => .ack (i + 1)
  | _ => .noReceipt

inductive Route where
  | silent | inner | outer | retained
  deriving DecidableEq

-- The workspace receipt selects a path. It cannot settle an output attempt.
def route (pending receipt : Bool) (response : Response) : Route :=
  if !pending then .silent else
  let i := if receipt then 1 else 2
  let s := accept (accept (.pending "batch") (.send i)) (reply i response)
  if (held s).isSome then .retained else if receipt then .inner else .outer

theorem retained_iff (p r : Bool) (d : Response) :
    route p r d = .retained ↔ p ∧ d ≠ .success := by
  cases p <;> cases r <;> cases d <;> decide

theorem acknowledged_iff (r : Bool) (d : Response) :
    route true r d = (if r then .inner else .outer) ↔ d = .success := by
  cases r <;> cases d <;> decide

-- Two observations of one cause. Different failures remain independent.
def deferrals (inner outer : Bool) : Nat :=
  inner.toNat + (outer && !inner).toNat

theorem single_reason (a b : Bool) :
    deferrals a b = (a || b).toNat := by cases a <;> cases b <;> decide

end HoiminOracle.EnvironmentDisposal
