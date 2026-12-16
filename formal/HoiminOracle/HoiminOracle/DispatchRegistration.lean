import HoiminOracle.DrainSnapshot
import HoiminOracle.CancellationPoolProjection

namespace HoiminOracle.DispatchRegistration

open DrainAccounting (Slot Event Walk)
open CancellationPool (Action)

-- The wrapper lives in the shell's task set. It can be dropped either
-- side of the first poll, independently of a request to abort it.
inductive Ticket where
  | free | submitted | discarded
  | owned (waiting : Bool) (stage : Slot)
  deriving Repr, DecidableEq

def Ticket.slot : Ticket → Slot
  | .free => .idle
  | .submitted => .queued
  | .discarded => .finished false true true
  | .owned _ stage => stage

inductive Op where
  | submit | poll | abort | drop | inner (event : Event)
  deriving Repr, DecidableEq

def next : Ticket → Op → Option Ticket
  | .free, .submit => some .submitted
  | .submitted, .poll => some (.owned true .queued)
  | .submitted, .abort => some .submitted
  | .submitted, .drop => some .discarded
  | .owned true s, .abort => some (.owned true s)
  | .owned true s, .drop => some (.owned false s)
  | .owned w s, .inner e =>
    if s = .idle then none else (DrainAccounting.move s e).map (.owned w)
  | _, _ => none

def changes : Ticket → Op → List Event
  | _, .submit => [.register]
  | .submitted, .drop => [.finish]
  | _, .inner e => [e]
  | _, _ => []

def insertions (i : Nat) : Op → List Action
  | .submit => [.insert i]
  | _ => []

def inserts : Action → Bool
  | .insert _ => true
  | _ => false

def dispatches : Action → Bool
  | .dispatch _ => true
  | _ => false

-- A trace records two projections. Gate operations can interleave
-- freely with the handoff, but an insertion belongs to one submission.
inductive Trace : List Ticket → List Action → List Event → List Ticket → Prop where
  | nil (xs) : Trace xs [] [] xs
  | gate {xs ys gs es a} (other : inserts a = false) (rest : Trace xs gs es ys) :
      Trace xs (a :: gs) es ys
  | worker {left right : List Ticket} {s t : Ticket} {op : Op} {gs es ys}
      (h : next s op = some t) (rest : Trace (left ++ t :: right) gs es ys) :
      Trace (left ++ s :: right) (insertions left.length op ++ gs) (changes s op ++ es) ys

theorem inner_ne_register {s t : Slot} {e : Event} (busy : s ≠ .idle)
    (h : DrainAccounting.move s e = some t) : e ≠ .register := by
  intro eq
  subst e
  cases s <;> simp_all [DrainAccounting.move]

variable {s t : Ticket} {op : Op} {xs ys : List Ticket} {gs : List Action} {es : List Event}

theorem handoff (ok : next s op = some t) (l r : List Slot) :
    Walk (l ++ s.slot :: r) (changes s op) (l ++ t.slot :: r) := by
  unfold next at ok
  split at ok <;> try contradiction
  all_goals first
    | (obtain rfl := Option.some.inj ok
       first
         | exact Walk.nil _
         | (apply Walk.cons (left := l) (right := r) _ (Walk.nil _); rfl))
    | (split at ok
       · contradiction
       obtain ⟨_, move, rfl⟩ := Option.map_eq_some_iff.mp ok
       exact Walk.cons (left := l) (right := r) move (Walk.nil _))

theorem registration (ok : next s op = some t) (i : Nat) :
    Event.register ∈ changes s op ↔ (insertions i op).any inserts = true := by
  unfold next at ok
  split at ok <;> try contradiction
  all_goals try solve | simp [changes, insertions, inserts]
  split at ok
  · contradiction
  rename_i busy
  obtain ⟨_, move, _⟩ := Option.map_eq_some_iff.mp ok
  simp [changes, insertions, Ne.symm (inner_ne_register busy move)]

theorem count_step (ok : next s op = some t) (i : Nat) :
    (changes s op).count .register = (insertions i op).countP inserts := by
  have h := registration ok i
  cases s <;> cases op <;> simp [changes, insertions, inserts] at h ⊢
  all_goals simp [Ne.symm h]

theorem Trace.conservation (h : Trace xs gs es ys) :
    es.count .register = gs.countP inserts := by
  induction h with
  | nil => rfl
  | gate skip _ ih => simp [skip, ih]
  | @worker left right s t op gs es ys step _ ih =>
    rw [List.count_append, List.countP_append, count_step step left.length, ih]

theorem Trace.walk (h : Trace xs gs es ys) :
    Walk (xs.map Ticket.slot) es (ys.map Ticket.slot) := by
  induction h with
  | nil => exact Walk.nil _
  | gate _ _ ih => exact ih
  | @worker left right s t op gs es ys step _ ih =>
    simp only [List.map_append, List.map_cons] at ih ⊢
    exact (handoff step _ _).append ih

theorem Trace.registered (h : Trace xs gs es ys) :
    Event.register ∈ es ↔ gs.any inserts = true := by
  induction h with
  | nil => simp
  | gate other _ ih => simp [other, ih]
  | @worker left right s t op gs es ys step _ ih =>
    simp [List.any_append, registration step left.length, ih]

-- A counterexample to deferring registration until the first poll.
-- Closing the gate cannot prevent an already inserted task being polled.
example :
    DrainAccounting.sample (DrainAccounting.total [.idle]) (DrainAccounting.total [.queued])
      (DrainAccounting.total [.queued]) (DrainAccounting.total [.queued])
      (DrainAccounting.total [.queued]) = ⟨true, true, true⟩ ∧
    (DrainAccounting.total [Ticket.submitted.slot]).report = (false, false) :=
  ⟨DrainAccounting.new_dispatch.2.1, rfl⟩

end HoiminOracle.DispatchRegistration
