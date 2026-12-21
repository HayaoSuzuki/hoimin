import Std

namespace HoiminOracle.RequestedHeap

/-- A successful allocation or resize requests bytes. A free has no request.
    The live delta can be negative for objects created outside the window. -/
structure Event where
  thread : Nat
  delta : Int
  request : Option Nat

structure Window where
  live : Int
  peak : Int
  calls : Nat
  allocated : Nat

def account (w : Window) (e : Event) : Window :=
  let live := w.live + e.delta
  ⟨live, max w.peak live, w.calls + (if e.request.isSome then 1 else 0),
    w.allocated + e.request.getD 0⟩

def observe (owner : Nat) (w : Window) (e : Event) : Window :=
  if e.thread == owner then account w e else w

/-- Interleaving arbitrary events from unrelated threads leaves all four
    observables equal to the isolated run, preserving owner event order. -/
theorem isolation (owner : Nat) (events : List Event) (w : Window) :
    events.foldl (observe owner) w =
      (events.filter fun e => e.thread == owner).foldl account w := by
  induction events generalizing w with
  | nil => rfl
  | cons e rest ih =>
    by_cases same : e.thread = owner <;> simp [observe, same, ih]

theorem shrink_counts_as_request (w : Window) (owner before after : Nat) :
    let result := observe owner w ⟨owner, (after : Int) - before, some after⟩
    result.calls = w.calls + 1 ∧ result.allocated = w.allocated + after := by
  simp [observe, account]

end HoiminOracle.RequestedHeap
