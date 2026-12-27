import HoiminOracle.EnvironmentDisposalDelivery
import HoiminOracle.EnvironmentDisposalBatch

namespace HoiminOracle.EnvironmentDisposal.Report

open Batch

variable {n : Nat} {s t : Registry n} {cs : List (Command n)}

-- The registry enumerates in worker order. Handle names are opaque
-- and need not sort in that order.
def rows (s : Registry n) : List (Fin n × Issue) :=
  (List.finRange n).filterMap fun i => (snapshot s i).map fun issue => (i, issue)

abbrev Payload := List (String × Issue)

def collect (name : Fin n → String) (s : Registry n) : Payload :=
  (rows s).map fun (i, issue) => (name i, issue)

theorem ordered (s : Registry n) :
    (rows s).Pairwise fun x y => x.1 < y.1 := by
  have sorted : (List.finRange n).Pairwise (· < ·) := by
    rw [List.pairwise_iff_getElem]
    intro i j _ _ lt
    simp only [List.getElem_finRange]
    exact lt
  apply sorted.filterMap
  intro i j lt x left y right
  obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp left
  obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp right
  exact lt

variable {name : Fin n → String}

def Distinct (name : Fin n → String) := ∀ i j, name i = name j → i = j

theorem unique (distinct : Distinct name) :
    ((collect name s).map Prod.fst).Nodup := by
  unfold collect
  rw [List.map_map]
  apply (ordered s).map
  exact fun x y lt eq => (Nat.ne_of_lt lt) (congrArg Fin.val (distinct _ _ eq))

theorem contains_iff (id : String) (issue : Issue) :
    (id, issue) ∈ collect name s ↔ ∃ i, name i = id ∧ snapshot s i = some issue := by
  simp [collect, rows, List.mem_finRange, Option.map_eq_some_iff]
  grind

theorem empty_iff : collect name s = [] ↔ ∀ i, snapshot s i = none := by
  simp [collect, rows, List.filterMap_eq_nil_iff, List.mem_finRange]

theorem persists (distinct : Distinct name) (h : execute s cs = some t)
    (id : String) (issue : Issue) (final : issue ≠ .deferred ∧ issue ≠ .awaitingReceipt)
    (was : (id, issue) ∈ collect name s) (other : Issue) :
    (id, other) ∈ collect name t ↔ other = issue := by
  obtain ⟨i, rfl, eq⟩ := (contains_iff id issue).mp was
  have kept := published_persists h i (by simp [eq, final.1]) (by simp [eq, final.2])
  rw [contains_iff]
  constructor
  · rintro ⟨j, same, obs⟩
    obtain rfl := distinct j i same
    exact Option.some.inj (obs.symm.trans (kept.trans eq))
  · rintro rfl
    exact ⟨_, rfl, kept.trans eq⟩

-- The public two-worker fixture assigns outcomes by sorted handle
-- name. Its baseline receipt identifies the rank belonging to worker 0.
namespace Pair

def rank (baseline worker : Fin 2) : Fin 2 :=
  if worker = 0 then baseline else if baseline = 0 then 1 else 0

def pool (byRank : Fin 2 → State) (baseline : Fin 2) : Registry 2 :=
  { slots := byRank ∘ rank baseline }

def order (byRank : Fin 2 → State) (baseline : Fin 2) : List (Fin 2) :=
  (rows (pool byRank baseline)).map fun row => rank baseline row.1

-- Use the same indices to attach names and receipts. A filtered row
-- cannot shift a surviving receipt to the other handle.
theorem reconstruct (byRank : Fin 2 → State) (baseline : Fin 2) (label : Fin 2 → String) :
    (order byRank baseline).filterMap
      (fun i => (observe (byRank i)).map fun result => (label i, result)) =
    collect (label ∘ rank baseline) (pool byRank baseline) := by
  unfold order collect rows
  generalize List.finRange 2 = workers
  induction workers with
  | nil => rfl
  | cons i rest ih =>
    cases h : observe (byRank (rank baseline i)) <;>
      simp [Batch.snapshot, pool, h] at ih ⊢ <;> exact ih

-- A reversed order is detectable exactly when both rows survive.
-- Distinct handles matter even for two identical causes.
theorem reverse_iff (byRank : Fin 2 → State) :
    order byRank 0 = order byRank 1 ↔
      observe (byRank 0) = none ∨ observe (byRank 1) = none := by
  have two : List.finRange 2 = [0, 1] := rfl
  cases left : observe (byRank 0) <;> cases right : observe (byRank 1) <;>
    simp [order, rows, two, Batch.snapshot, pool, rank, left, right]

theorem visible_iff (byRank : Fin 2 → State) (baseline i : Fin 2) :
    i ∈ order byRank baseline ↔ (observe (byRank i)).isSome := by
  have two : List.finRange 2 = [0, 1] := rfl
  have casesTwo (x : Fin 2) : x = 0 ∨ x = 1 := by omega
  rcases casesTwo baseline with rfl | rfl <;> rcases casesTwo i with rfl | rfl <;>
    cases left : observe (byRank 0) <;> cases right : observe (byRank 1) <;>
    simp [order, rows, two, Batch.snapshot, pool, rank, left, right]

end Pair

-- Empty corresponds to none. A send while empty carries no environment
-- diagnostic. Only the first send with a pending batch counts here.
inductive Signal where
  | refresh (current : Option String)
  | output (e : Notice)
  deriving DecidableEq

def message (render : Payload → String) (issues : Payload) : Option String :=
  if issues.isEmpty then none else some (render issues)

def update (d : Option Delivery) : Signal → Option Delivery
  | .refresh current =>
    match d with
    | none | some (.pending _) => current.map Delivery.pending
    | _ => d
  | .output e => d.map fun status => accept status e

def credit : Option Delivery → Nat
  | none | some (.pending _) => 1
  | _ => 0

def starts : Option Delivery → Signal → Nat
  | some (.pending _), .output (.send _) => 1
  | _, _ => 0

def writes (d : Option Delivery) : List Signal → Nat
  | [] => 0
  | e :: es => starts d e + writes (update d e) es

theorem balance (d : Option Delivery) (es : List Signal) :
    writes d es + credit (es.foldl update d) = credit d := by
  induction es generalizing d with
  | nil => simp [writes]
  | cons e es ih =>
    rw [writes, List.foldl_cons, Nat.add_assoc, ih]
    cases d with
    | none =>
      cases e with
      | refresh current => cases current <;> rfl
      | output => rfl
    | some status =>
      cases status <;> cases e with
      | refresh current => cases current <;> rfl
      | output notice => cases notice <;> simp [starts, update, accept] <;> first | rfl | split <;> rfl

theorem at_most_once (es : List Signal) : writes none es ≤ 1 := by
  have eq := balance none es
  simp [credit] at eq
  omega

theorem latest (earlier : Option String) (render : Payload → String) (id : String) (issue : Issue)
    (present : (id, issue) ∈ collect name s) (i : Nat) :
    [Signal.refresh (message render (collect name s)), .output (.send i)].foldl update
      (earlier.map Delivery.pending) = some (.awaiting i (render (collect name s))) := by
  have nonempty : collect name s ≠ [] := List.ne_nil_of_mem present
  cases earlier <;> simp [message, nonempty, update, accept]

theorem acknowledged (es : List Signal) :
    es.foldl update (some .acknowledged) = some .acknowledged := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> exact ih

theorem frozen (i : Nat) (payload : String) (es : List Signal) :
    es.foldl update (some (.awaiting i payload)) =
      if Signal.output (.ack i) ∈ es then some .acknowledged else some (.awaiting i payload) := by
  induction es with
  | nil => simp
  | cons e es ih =>
    cases e with
    | refresh => simpa [update] using ih
    | output notice =>
      cases notice with
      | ack j =>
        by_cases same : i = j
        · subst j
          simp [update, accept, acknowledged]
        · simp [update, accept, same, ih]
      | _ => simpa [update, accept] using ih

end HoiminOracle.EnvironmentDisposal.Report
