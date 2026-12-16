import HoiminOracle.TimedAdmission

namespace HoiminOracle.TimedAdmission

-- Tick once before each operation. Both workers have already been
-- inserted. Stop generating actions once both decisions are final.
def operations : List Action :=
  [.publish, .stop, .enter 0, .enter 1, .admit 0, .admit 1]

def tick (deadline : Nat) (s : State) (a : Action) : Option State :=
  step deadline { s with now := s.now + 1 } a

def work : Phase → Nat
  | .queued => 2
  | .setup => 1
  | _ => 0

def jobs (s : State) := work (s.task 0) + work (s.task 1)

def remaining (s : State) : Nat :=
  jobs s + (if s.stopped then 0 else 1) + (if s.published.isSome then 0 else 1)

def paths (deadline : Nat) (s : State) : Nat → List (List Action)
  | 0 => if jobs s = 0 then [[]] else []
  | fuel + 1 =>
    if jobs s = 0 then [[]] else
    operations.flatMap fun a =>
      match tick deadline s a with
      | none => []
      | some u => (paths deadline u fuel).map (a :: ·)

-- An independent acceptance predicate with no search depth bound.
def complete (deadline : Nat) (s : State) : List Action → Prop
  | [] => jobs s = 0
  | a :: rest => jobs s ≠ 0 ∧ a ∈ operations ∧
      ∃ u, tick deadline s a = some u ∧ complete deadline u rest

variable {s t : State} {deadline : Nat} {a : Action}

theorem decreases (allowed : a ∈ operations) (ok : tick deadline s a = some t) :
    remaining t < remaining s := by
  have bound (u : State) : work (entry u deadline) ≤ 1 := by
    unfold entry
    split
    · decide
    split <;> decide
  have final (u : State) : work (admission u deadline) = 0 := by
    unfold admission
    split
    · rfl
    split <;> rfl
  have queued : work .queued = 2 := rfl
  have prep : work .setup = 1 := rfl
  simp [operations] at allowed
  rcases allowed with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [tick, step] at ok <;> obtain ⟨guard, rfl⟩ := ok <;>
    simp [remaining, jobs, State.set, guard, final, queued, prep] <;> grind

theorem covers (fuel : Nat) (enough : remaining s ≤ fuel) (actions : List Action) :
    actions ∈ paths deadline s fuel ↔ complete deadline s actions := by
  induction fuel generalizing s actions with
  | zero =>
    have done : jobs s = 0 := by unfold remaining at enough; omega
    cases actions <;> simp [paths, complete, done]
  | succ fuel ih =>
    by_cases done : jobs s = 0
    · cases actions <;> simp [paths, complete, done]
    simp only [paths, done, ↓reduceIte, List.mem_flatMap]
    constructor
    · rintro ⟨a, allowed, member⟩
      cases eq : tick deadline s a with
      | none => simp [eq] at member
      | some u =>
        simp [eq] at member
        obtain ⟨rest, listed, rfl⟩ := member
        have := decreases allowed eq
        exact ⟨done, allowed, u, eq, (ih (s := u) (by omega) rest).mp listed⟩
    · cases actions with
      | nil => exact fun h => False.elim (done h)
      | cons a rest =>
        rintro ⟨_, allowed, u, eq, tail⟩
        have := decreases allowed eq
        refine ⟨a, allowed, ?_⟩
        simp [eq, (ih (s := u) (by omega) rest).mpr tail]

theorem exhaustive (actions : List Action) :
    actions ∈ paths deadline (initial 2) 6 ↔ complete deadline (initial 2) actions :=
  covers 6 (by decide) actions

def cases : List (Nat × List Action) :=
  (List.range 8).flatMap fun d => (paths d (initial 2) 6).map (d, ·)

structure Row where
  action : Action
  first : Phase
  second : Phase

def rows (deadline : Nat) (s : State) : List Action → Option (List Row)
  | [] => some []
  | a :: rest => do
    let u ← tick deadline s a
    return ⟨a, u.task 0, u.task 1⟩ :: (← rows deadline u rest)

def expand (actions : List Action) := actions.flatMap fun a => [.advance 1, a]

theorem replay {actions : List Action} (ok : complete deadline s actions) :
    ∃ t data, run deadline s (expand actions) = some t ∧ jobs t = 0 ∧
      rows deadline s actions = some data ∧ data.length = actions.length := by
  induction actions generalizing s with
  | nil => exact ⟨s, [], rfl, ok, rfl, rfl⟩
  | cons a rest ih =>
    obtain ⟨_, _, u, h, tail⟩ := ok
    obtain ⟨t, data, done, final, listed, len⟩ := ih tail
    refine ⟨t, ⟨a, u.task 0, u.task 1⟩ :: data, ?_, final, ?_, by simp [len]⟩
    · change (tick deadline s a).bind (fun v => run deadline v (expand rest)) = _
      rw [h]
      exact done
    · simp [rows, h, listed]

def audit : Bool :=
  cases.length == 704 && cases.all fun (d, actions) =>
    match rows d (initial 2) actions with
    | none => false
    | some data => data.length == actions.length

-- The token wins even at entry expiry. An external request has to
-- wait for the second check. Replaying an entry or admission is invalid.
def sensitive : Bool := Id.run do
  let some stopped := step 0 (initial 2) .stop | return false
  let some external := step 0 (initial 2) .publish | return false
  let some ready := step 1 external (.enter 0) | return false
  let some shut := step 1 ready (.advance 1) | return false
  let some done := step 1 shut (.admit 0) | return false
  return entry stopped 0 == .entryCancelled && entry external 0 == .entryExpired &&
    done.task 0 == .cancelled && (step 1 ready (.enter 0)).isNone &&
    (step 1 done (.admit 0)).isNone && (step 1 done (.admit 1)).isNone

theorem distinguishes : sensitive = true := by decide +kernel

end HoiminOracle.TimedAdmission
