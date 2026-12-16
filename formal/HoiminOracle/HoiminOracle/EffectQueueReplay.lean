import HoiminOracle.EffectQueueProofs

namespace HoiminOracle.EffectQueue

open Completion (Ledger Work Reply Command)
open EffectRouting (Effect Offer)

-- A serialized driver for queue heads. The general trace also permits
-- out-of-order completions for requests already taken from the queue.
inductive Op where
  | issue (kind : Effect) (work : Work)
  | complete (reply : Reply) (consume : Bool)
  | retry | retire | sweep | observe
  deriving Repr

structure Replay where
  last : Ledger
  queue : List Item
  commands : List Command := []
  offers : List Offer := []
  snapshots : List (List Nat) := []

def replay (s : Ledger) (q : List Item) : List Op → Option Replay
  | [] => some { last := s, queue := q }
  | .issue k w :: rest =>
    if s.next < Completion.limit then
      (replay (s.issue w) (q ++ [⟨k, s.next⟩]) rest).map fun x =>
        { x with commands := .issue w :: x.commands }
    else none
  | .complete reply consume :: rest =>
    match q with
    | [] => none
    | head :: tail =>
      if s.classify head.id reply = .ok then
        (replay (s.finish head.id) (if consume then tail else q) rest).map fun x =>
          { x with commands := .complete head.id reply :: x.commands
                   offers := if consume then offer s head true :: x.offers else x.offers }
      else none
  | .retry :: rest => if q.isEmpty then none else replay s q rest
  | .retire :: rest =>
    (replay s.retire q rest).map fun x => { x with commands := .retire :: x.commands }
  | .sweep :: rest => replay s (q.filter (live s)) rest
  | .observe :: rest =>
    (replay s q rest).map fun x => { x with snapshots := q.map Item.id :: x.snapshots }

theorem replay_trace {s q ops x} (ok : replay s q ops = some x) :
    Trace s q x.commands x.offers x.last x.queue := by
  induction ops generalizing s q x with
  | nil =>
    simp [replay] at ok
    subst x
    exact .nil _ _
  | cons op rest ih =>
    cases op with
    | issue k w =>
      rw [replay] at ok
      split at ok
      · rename_i room
        obtain ⟨_, step, rfl⟩ := Option.map_eq_some_iff.mp ok
        exact .issue room (ih step)
      · contradiction
    | complete reply consume =>
      cases q with
      | nil => simp [replay] at ok
      | cons head tail =>
        simp only [replay] at ok
        split at ok
        · rename_i valid
          obtain ⟨_, step, rfl⟩ := Option.map_eq_some_iff.mp ok
          cases consume
          · exact .complete valid (ih step)
          · exact .take (.complete valid (ih step))
        · contradiction
    | retry =>
      cases q with
      | nil => simp [replay] at ok
      | cons => exact .retry (ih ok)
    | retire =>
      rw [replay] at ok
      obtain ⟨_, step, rfl⟩ := Option.map_eq_some_iff.mp ok
      exact .retire (ih step)
    | sweep => exact .sweep (ih ok)
    | observe =>
      rw [replay] at ok
      obtain ⟨_, step, rfl⟩ := Option.map_eq_some_iff.mp ok
      have projected := ih step
      exact projected

end HoiminOracle.EffectQueue
