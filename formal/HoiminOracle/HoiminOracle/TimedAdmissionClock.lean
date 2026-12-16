import HoiminOracle.TimedAdmissionCases

namespace HoiminOracle.TimedAdmission

-- Elapsed times can be zero. At equal timestamps the list still
-- specifies the order of observations under the respective locks.
abbrev Samples := List (Nat × Row)

def accepts (deadline : Nat) (s : State) : Samples → Prop
  | [] => jobs s = 0
  | (gap, row) :: rest =>
    jobs s ≠ 0 ∧ row.action ∈ operations ∧
    ∃ u, step deadline { s with now := s.now + gap } row.action = some u ∧
      u.task 0 = row.first ∧ u.task 1 = row.second ∧ accepts deadline u rest

-- Only the number of operations strictly before the deadline matters
-- for admission. The first publication timestamp itself is not preserved.
def early (deadline now : Nat) : Samples → Nat
  | [] => 0
  | (gap, _) :: rest =>
    if now + gap < deadline then early deadline (now + gap) rest + 1 else 0

def same (s t : State) : Prop :=
  s.task = t.task ∧ s.stopped = t.stopped ∧ s.published.isSome = t.published.isSome

variable {s t u : State} {d e : Nat} {a : Action} {xs : Samples}

theorem correspond (related : same s t) (allowed : a ∈ operations)
    (cut : s.now < d ↔ t.now < e) (ok : step d s a = some u) :
    ∃ v, step e t a = some v ∧ same u v ∧ u.now = s.now ∧ v.now = t.now := by
  obtain ⟨tasks, token, flag⟩ := related
  have ge : d ≤ s.now ↔ e ≤ t.now := by omega
  have en : entry s d = entry t e := by simp [entry, token, ge]
  have ad : admission s d = admission t e := by simp [admission, token, flag, ge]
  cases a with
  | advance => simp [operations] at allowed
  | _ =>
    simp [step] at ok
    obtain ⟨guard, rfl⟩ := ok
    simp [step, same, State.set, ← tasks, ← token, ← flag, ← en, ← ad, guard]

theorem early_bound (d now : Nat) (xs : Samples) : early d now xs ≤ xs.length := by
  induction xs generalizing now with
  | nil => exact Nat.le_refl _
  | cons item rest ih =>
    rcases item with ⟨gap, row⟩
    have := ih (now + gap)
    simp [early]
    split <;> omega

theorem late (h : d ≤ s.now) (xs : Samples) : early d s.now xs = 0 := by
  cases xs with
  | nil => rfl
  | cons item rest =>
    rcases item with ⟨gap, row⟩
    simp [early, show ¬s.now + gap < d by omega]

theorem normalize (related : same s t) (ok : accepts d s xs)
    (count : e - (t.now + 1) = early d s.now xs) :
    complete e t (xs.map fun x => x.2.action) ∧
    rows e t (xs.map fun x => x.2.action) = some (xs.map Prod.snd) := by
  induction xs generalizing s t with
  | nil =>
    simp only [accepts, jobs, related.1] at ok
    exact ⟨ok, rfl⟩
  | cons item rest ih =>
    rcases item with ⟨gap, row⟩
    obtain ⟨busy, allowed, u, h, first, second, tail⟩ := ok
    simp only [early] at count
    have cut : s.now + gap < d ↔ t.now + 1 < e := by split at count <;> omega
    obtain ⟨v, next, rel, atU, atV⟩ := correspond
      (s := { s with now := s.now + gap }) (t := { t with now := t.now + 1 })
      (e := e) related allowed cut h
    change v.now = t.now + 1 at atV
    have rem : e - (v.now + 1) = early d u.now rest := by
      change u.now = s.now + gap at atU
      split at count
      · rw [atU]
        omega
      · rw [late (s := u) (by omega)]
        omega
    obtain ⟨done, emitted⟩ := ih rel tail rem
    change tick e t row.action = some v at next
    have active : jobs t ≠ 0 := by simpa [jobs, related.1] using busy
    refine ⟨⟨active, allowed, v, next, done⟩, ?_⟩
    simp [rows, next, emitted, ← rel.1, first, second]

theorem length_bound {actions : List Action} (ok : complete d s actions) :
    actions.length ≤ remaining s := by
  induction actions generalizing s with
  | nil => exact Nat.zero_le _
  | cons a rest ih =>
    obtain ⟨_, allowed, u, h, tail⟩ := ok
    have := decreases allowed h
    have shorter := ih tail
    simp only [List.length_cons]
    omega

-- Every complete pair of observations at arbitrary nondecreasing times
-- has a representative among the generated cases, with identical phases
-- for both tasks at every operation. Nothing is assumed about tick sizes.
theorem represented (ok : accepts d (initial 2) xs) :
    ∃ item ∈ cases, rows item.1 (initial 2) item.2 = some (xs.map Prod.snd) := by
  let cutoff := early d 0 xs + 1
  let actions := xs.map fun x => x.2.action
  have self : same (initial 2) (initial 2) := ⟨rfl, rfl, rfl⟩
  obtain ⟨done, emitted⟩ := normalize (e := cutoff) self ok (by simp [initial, cutoff])
  have len : actions.length ≤ 6 := length_bound done
  have bound := early_bound d 0 xs
  simp only [actions, List.length_map] at len
  refine ⟨(cutoff, actions), ?_, emitted⟩
  apply List.mem_flatMap.mpr
  refine ⟨cutoff, List.mem_range.mpr ?_, List.mem_map.mpr ⟨actions, exhaustive _ |>.mpr done, rfl⟩⟩
  unfold cutoff
  omega

-- The second Rust clock holds all early observations at the origin
-- and all other observations at the cutoff, including any late ones.
def ties (deadline now elapsed : Nat) : List Row → Samples
  | [] => []
  | row :: rest =>
    let atTick := if now + 1 < deadline then 0 else 1
    (atTick - elapsed, row) :: ties deadline (now + 1) atTick rest

theorem ties_preserve {actions : List Action} {data : List Row}
    (ok : complete d s actions) (listed : rows d s actions = some data)
    (related : same s t) (bound : t.now ≤ 1) (before : s.now < d → t.now = 0) :
    accepts 1 t (ties d s.now t.now data) := by
  induction actions generalizing s t data with
  | nil =>
    simp [rows] at listed
    subst data
    simpa only [accepts, ties, jobs, ← related.1] using (show jobs s = 0 from ok)
  | cons a rest ih =>
    obtain ⟨busy, allowed, u, h, tail⟩ := ok
    cases eq : rows d u rest with
    | none => simp [rows, h, eq] at listed
    | some later =>
      simp [rows, h, eq] at listed
      subst data
      let atTick := if s.now + 1 < d then 0 else 1
      have clock : t.now + (atTick - t.now) = atTick := by
        unfold atTick
        split <;> omega
      have cut : s.now + 1 < d ↔ atTick < 1 := by unfold atTick; split <;> omega
      obtain ⟨v, next, rel, atU, atV⟩ := correspond
        (s := { s with now := s.now + 1 }) (t := { t with now := atTick })
        (e := 1) related allowed cut h
      change u.now = s.now + 1 at atU
      change v.now = atTick at atV
      have active : jobs t ≠ 0 := by simpa [jobs, related.1] using busy
      have lim : v.now ≤ 1 := by rw [atV]; unfold atTick; split <;> omega
      have earlyTick : u.now < d → v.now = 0 := by omega
      have recursed := ih tail eq rel lim earlyTick
      rw [atU, atV] at recursed
      simp only [ties, accepts]
      refine ⟨active, allowed, v, ?_, by rw [rel.1], by rw [rel.1], recursed⟩
      change step 1 { t with now := t.now + (atTick - t.now) } a = some v
      rw [clock]
      exact next

theorem tied_case {item : Nat × List Action} (member : item ∈ cases) :
    ∃ data, rows item.1 (initial 2) item.2 = some data ∧
      accepts 1 (initial 2) (ties item.1 0 0 data) := by
  obtain ⟨d, _, h⟩ := List.mem_flatMap.mp member
  obtain ⟨actions, listed, rfl⟩ := List.mem_map.mp h
  have done := (exhaustive _).mp listed
  obtain ⟨_, data, _, _, collected, _⟩ := replay done
  exact ⟨data, collected, ties_preserve done collected ⟨rfl, rfl, rfl⟩ (by decide) (fun _ => rfl)⟩

end HoiminOracle.TimedAdmission
