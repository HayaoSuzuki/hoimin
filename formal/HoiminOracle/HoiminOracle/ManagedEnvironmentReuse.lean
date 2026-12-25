import HoiminOracle.ManagedEnvironmentScoring

namespace HoiminOracle.ManagedEnvironment.Reuse

open Admission (after)
open Completion (Result reusable)

-- One finished request at the registry boundary. Admission supplies
-- the actual ticket and spawn checks. Results for unattempted tests
-- are ignored. Each call samples the seal at reservation time.
structure Request where
  ticket : DispatchRegistration.Ticket
  sealed : Bool
  hook : Admission.Sample
  test : Admission.Sample
  deadline : Nat
  receipt : Option EnvironmentDisposal.Outcome
  result : Result

def decideRequest (s : Slot) (r : Request) :=
  Admission.decideRun r.ticket s r.sealed r.hook r.test r.deadline
    (EnvironmentDisposal.admitted r.receipt)

def finish (s : Slot) (r : Request) :=
  after s (reusable r.result) (decideRequest s r)

def preparation (s : Slot) : Event := if s == .unused then .create else .reset

-- This projection uses the local Trace gates. A denied test retires
-- from ready without a launch. An unconfirmed child retires from
-- running. No global scheduler stop is inferred from a registry seal.
def events (s : Slot) (a : Admission.Outcome) (result : Result) : List Event :=
  match a with
  | .discarded | .unavailable => []
  | .deniedHook _ | .failedHook => [preparation s, .failed]
  | .deniedTest _ => [preparation s, .seeded, .reaped]
  | .attempted => [preparation s, .seeded, .launch, (Scoring.result result).getD .reaped]

def history (s : Slot) : List Request → List Event
  | [] => []
  | r :: rs => events s (decideRequest s r) r.result ++ history (finish s r) rs

variable {s t : Slot} {r : Request} {es : List Event}

theorem refused (blocked : (Admission.reserve s r.sealed).isSome = false) :
    decideRequest s r = .discarded ∨ decideRequest s r = .unavailable := by
  have no : Admission.reserve s r.sealed = none := by
    cases h : Admission.reserve s r.sealed <;> simp_all
  unfold decideRequest Admission.decideRun
  split <;> simp [no]

private theorem returned (v : Result) :
    Trace .running [(Scoring.result v).getD .reaped] (if reusable v then .dirty else .retired) := by
  rw [← Scoring.reusable]
  cases h : Scoring.result v with
  | none => exact .cons (g := .closed) rfl (.nil _)
  | some e => exact .cons (Scoring.release h .accepting) (.nil _)

private theorem granted (v : Result) (a : Admission.Outcome)
    (valid : s = .unused ∨ s = .dirty) :
    Trace s (events s a v) (after s (reusable v) a) := by
  have h : ∃ p, step .accepting s (preparation s) = some p ∧
      step .accepting p .failed = some .retired ∧ step .accepting p .seeded = some .ready := by
    rcases valid with rfl | rfl
    · exact ⟨.creating, rfl, rfl, rfl⟩
    · exact ⟨.resetting, rfl, rfl, rfl⟩
  obtain ⟨p, start, bad, ok⟩ := h
  cases a with
  | discarded | unavailable => exact .nil _
  | deniedHook | failedHook => exact .cons start (.cons bad (.nil _))
  | deniedTest => exact .cons start (.cons ok (.cons (g := .closed) rfl (.nil _)))
  | attempted => exact .cons start (.cons ok (.cons (g := .accepting) rfl (returned v)))

theorem one (s : Slot) (r : Request) :
    Trace s (events s (decideRequest s r) r.result) (finish s r) := by
  unfold finish
  cases claim : (Admission.reserve s r.sealed).isSome with
  | true => exact granted _ _ (Admission.reservation_iff.mp claim).2
  | false =>
    rcases refused claim with h | h <;> rw [h] <;> exact .nil _

private theorem append {u : Slot} {more : List Event}
    (h : Trace s es t) (tail : Trace t more u) : Trace s (es ++ more) u := by
  induction h with
  | nil => exact tail
  | cons head _ ih => exact .cons head (ih tail)

theorem replay (s : Slot) (rs : List Request) :
    Trace s (history s rs) (rs.foldl finish s) := by
  induction rs generalizing s with
  | nil => exact .nil _
  | cons r rs ih => exact append (one s r) (ih _)

theorem retired (rs : List Request) :
    history .retired rs = [] ∧ rs.foldl finish .retired = .retired := by
  induction rs with
  | nil => exact ⟨rfl, rfl⟩
  | cons r rs ih =>
    have no : (Admission.reserve .retired r.sealed).isSome = false := by
      cases r.sealed <;> simp [Admission.reserve, step]
    rcases refused no with h | h <;>
      simp [history, finish, h, after, events] at ih ⊢ <;> exact ih

-- Erase everything except a reusable return and the reservation
-- that consumes it. The final return can instead be followed by
-- destruction, so it need not have a matching reset.
inductive Mark where
  | completed | reset
  deriving DecidableEq, Repr

def mark (e : Event) : Option Mark :=
  if e.returned then some .completed else if e == .reset then some .reset else none

def pending (s : Slot) : List Mark := if s == .dirty then [.completed] else []

private theorem local_pair {g : Gate} {e : Event} (ok : step g s e = some t)
    (ordinary : e ≠ .destroy) :
    pending s ++ (mark e).toList =
      (if e == .reset then [.completed, .reset] else []) ++ pending t := by
  unfold step at ok
  split at ok <;> simp at ok <;> subst t <;> first | contradiction | rfl

private theorem spent (h : Trace s es t) (done : destroyed s = 1) :
    es.filterMap mark = [] ∧ es.count .reset = 0 ∧ destroyed t = 1 := by
  induction h with
  | nil => exact ⟨rfl, rfl, done⟩
  | @cons s d t g e es head _ ih =>
    have facts : mark e = none ∧ e ≠ .reset ∧ destroyed d = 1 := by
      unfold step at head
      split at head <;> simp at head <;> subst d <;> simp [destroyed] at done <;> decide
    obtain ⟨empty, zero, last⟩ := ih facts.2.2
    simp [facts.1, facts.2.1, empty, zero, last]

def pairs (n : Nat) : List Mark := (List.replicate n [Mark.completed, .reset]).flatten

theorem alternating (h : Trace s es t) :
    ∃ last, pending s ++ es.filterMap mark =
      pairs (es.count .reset) ++ pending last ∧ (destroyed t = 0 → last = t) := by
  induction h with
  | nil => exact ⟨_, by simp [pairs], fun _ => rfl⟩
  | @cons s d t g e es head tail ih =>
    by_cases endWork : e = .destroy
    · subst e
      have dest : d = .destroying := by
        unfold step at head
        split at head <;> simp_all
      subst d
      obtain ⟨empty, zero, last⟩ := spent tail rfl
      exact ⟨s, by simp [mark, Event.returned, empty, zero, pairs],
        by simp [last]⟩
    obtain ⟨last, order, intact⟩ := ih
    refine ⟨last, ?_, intact⟩
    have cons : (e :: es).filterMap mark = (mark e).toList ++ es.filterMap mark := by
      cases hm : mark e <;> simp [hm]
    rw [cons, ← List.append_assoc, local_pair head endWork, List.append_assoc, order]
    by_cases reset : e = .reset
    · subst e
      simp [pairs, List.replicate_succ]
    · simp [reset]

theorem per_worker {n : Nat} {p : Pool.State} {cs : List Pool.Command}
    (h : Pool.run n {} cs = some p) (w : Nat) (before : destroyed (p.slots w) = 0) :
    (Pool.project w cs).filterMap mark =
      pairs ((Pool.project w cs).count .reset) ++ pending (p.slots w) := by
  obtain ⟨last, order, endSlot⟩ := alternating (Pool.projection h w)
  rw [endSlot before] at order
  exact order

end HoiminOracle.ManagedEnvironment.Reuse
