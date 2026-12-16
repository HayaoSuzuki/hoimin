import HoiminOracle.DispatchRegistrationProofs

namespace HoiminOracle.DispatchRegistration

abbrev Route := List (Bool × Op)

-- False selects the baseline, true the mutant. Each worker has its own
-- current-thread executor. The driver alone decides which one progresses.
def weave : List Op → List Op → List Route
  | [], [] => [[]]
  | a :: l, [] => (weave l []).map ((false, a) :: ·)
  | [], b :: r => (weave [] r).map ((true, b) :: ·)
  | a :: l, b :: r =>
    (weave l (b :: r)).map ((false, a) :: ·) ++
    (weave (a :: l) r).map ((true, b) :: ·)
termination_by l r => l.length + r.length

inductive Interleaves : List Op → List Op → Route → Prop where
  | nil : Interleaves [] [] []
  | left {a l r p} (rest : Interleaves l r p) :
      Interleaves (a :: l) r ((false, a) :: p)
  | right {b l r p} (rest : Interleaves l r p) :
      Interleaves l (b :: r) ((true, b) :: p)

theorem covers {l r : List Op} {p : Route} (h : Interleaves l r p) : p ∈ weave l r := by
  induction h with
  | nil => simp [weave]
  | @left a l r p _ ih =>
    cases r <;> rw [weave]
    · exact List.mem_map.mpr ⟨p, ih, rfl⟩
    · exact List.mem_append_left _ (List.mem_map.mpr ⟨p, ih, rfl⟩)
  | @right b l r p _ ih =>
    cases l <;> rw [weave]
    · exact List.mem_map.mpr ⟨p, ih, rfl⟩
    · exact List.mem_append_right _ (List.mem_map.mpr ⟨p, ih, rfl⟩)

def scripts : List (List Op) :=
  [[.abort, .drop], [.poll, .inner .finish], [.poll, .abort, .drop, .inner .finish]]

def routes : List Route :=
  scripts.flatMap fun l => scripts.flatMap fun r =>
    (weave l r).map (fun p => (false, .submit) :: (true, .submit) :: p)

structure Observation where
  side : Bool
  op : Op
  active : Nat
  idle : Bool
  deriving Repr, DecidableEq

def rows (x y : Ticket) : Route → Option (List Observation)
  | [] => some []
  | (side, op) :: rest => do
    let t ← next (if side then y else x) op
    let a := if side then x else t
    let b := if side then t else y
    let counts := DrainAccounting.total [a.slot, b.slot]
    return ⟨side, op, counts.tasks, counts.idle⟩ :: (← rows a b rest)

def audit : Bool := Id.run do
  unless routes.length == 154 do return false
  let mut size := 0
  for route in routes do
    let some data := rows .free .free route | return false
    unless data.length == route.length && data.take 2 ==
        [⟨false, .submit, 1, false⟩, ⟨true, .submit, 2, false⟩] do return false
    unless data.getLast?.any (fun o => o.active == 0 && o.idle) do return false
    unless data.dropLast.all (fun o => o.active != 0 && !o.idle) do return false
    size := size + data.length
  return size == 1324

def sensitive : Bool :=
  (next .submitted .submit).isNone &&
  (next .discarded .poll).isNone &&
  (next (.owned false .queued) .drop).isNone &&
  (next (.owned true .queued) (.inner .register)).isNone &&
  (next .submitted .abort == some .submitted) &&
  (next (.owned true .queued) .drop == some (.owned false .queued))

end HoiminOracle.DispatchRegistration
