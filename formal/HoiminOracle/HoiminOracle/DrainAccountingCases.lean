import HoiminOracle.DrainSnapshot

namespace HoiminOracle.DrainAccounting

def bits := [false, true]

def slots : List Slot :=
  [.idle, .queued, .prepared, .spawned, .watching, .disposed] ++
  (bits.flatMap fun b => bits.map fun r => Slot.draining b r) ++
  ([Slot.joined, Slot.finished].flatMap fun build =>
    bits.flatMap fun b => bits.flatMap fun r => bits.map fun c => build b r c)

def events : List Event :=
  [.register, .prepare, .spawn, .watch, .dispose, .reap false, .reap true,
    .join false, .join true, .finish]

theorem all_slots (s : Slot) : s ∈ slots := by
  cases s with
  | draining b r => cases b <;> cases r <;> decide
  | joined b r c | finished b r c => cases b <;> cases r <;> cases c <;> decide
  | _ => decide

theorem all_events (e : Event) : e ∈ events := by
  cases e with
  | reap b | join b => cases b <;> decide
  | _ => decide

-- Encode one worker's edges once. Each row also contains its aggregate
-- observation alongside every other worker in the same slot order.
structure Row where
  edges : List (Event × Nat)
  pairs : List Counters

def row (s : Slot) : Row :=
  ⟨events.filterMap fun e => (move s e).map fun t => (e, slots.idxOf t),
   slots.map fun t => total [s, t]⟩

def table := slots.map row

def follow (r : Row) (e : Event) : Option Nat :=
  (r.edges.find? fun edge => edge.1 == e).map Prod.snd

def checked (s : Slot) (r : Row) : Bool :=
  r.edges.length == (events.filter fun e => (move s e).isSome).length &&
  (events.all fun e => (follow r e).bind (fun j => slots[j]?) == move s e) &&
  r.pairs == slots.map (fun t => total [s, t])

theorem edge_correct {s : Slot} {r : Row} (ok : checked s r = true) (e : Event) :
    (follow r e).bind (fun j => slots[j]?) = move s e := by
  simp only [checked, Bool.and_eq_true, List.all_eq_true, beq_iff_eq] at ok
  exact ok.1.2 e (all_events e)

theorem pair_correct {s : Slot} {r : Row} (ok : checked s r = true)
    {i : Nat} {t : Slot} (atIndex : slots[i]? = some t) :
    r.pairs[i]? = some (total [s, t]) := by
  simp only [checked, Bool.and_eq_true, beq_iff_eq] at ok
  simp [ok.2, atIndex]

def audit : Bool := Id.run do
  unless slots.length == 26 && slots.eraseDups.length == 26 &&
      events.length == 10 && events.eraseDups.length == 10 do return false
  let mut edges := 0
  let mut idle := 0
  for s in slots do
    let r := row s
    unless checked s r do return false
    edges := edges + r.edges.length
    idle := idle + r.pairs.countP Counters.idle
  return edges == 39 && idle == 25

def sensitive : Bool :=
  let watch := row .watching
  let lost := row (.finished false false true)
  let detached := row (.finished true true true)
  !(checked .watching { watch with edges := watch.edges.drop 1 }) &&
  !(checked .watching { watch with edges := watch.edges.map fun (e, j) =>
      (e, if e == .reap false then slots.idxOf (.draining true true) else j) }) &&
  !(checked (.finished false false true) { lost with pairs := (row .idle).pairs }) &&
  !(checked (.finished true true true) { detached with pairs := (row .idle).pairs })

end HoiminOracle.DrainAccounting
