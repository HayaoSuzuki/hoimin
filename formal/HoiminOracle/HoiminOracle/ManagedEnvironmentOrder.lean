import HoiminOracle.ManagedEnvironmentContention

namespace HoiminOracle.ManagedEnvironment.Contention

variable {k : Nat}

-- Keep the actual ticket IDs. Cardinalities would also agree if an old
-- result overwrote a newer reservation for the same worker.
def live (a : Fin k → Nat) (p : State k) (w : Nat) : List (Fin k) :=
  (List.finRange k).filter fun i => a i == w && (p.jobs i).phase == .holding

def grant (a : Fin k → Nat) (w : Nat) (q : State k) : Command k → List (Fin k)
  | .act i .claim => if a i = w ∧ (q.jobs i).phase = .holding then [i] else []
  | _ => []

def claims (a : Fin k → Nat) (w : Nat) (p : State k) : List (Command k) → List (Fin k)
  | [] => []
  | c :: cs =>
    match next a p c with
    | some q => grant a w q c ++ claims a w q cs
    | none => []

def publication (a : Fin k → Nat) (w : Nat) : Command k → Option (Fin k × Bool)
  | .act i (.publish ok) => if a i = w then some (i, ok) else none
  | _ => none

variable {a : Fin k → Nat} {p q : State k} {w : Nat} {i : Fin k}
  {c : Command k} {cs : List (Command k)} {op : Op} {y : Job} {t : Slot}

theorem live_iff : i ∈ live a p w ↔ Owns a p w i := by
  simp [live, Owns]

theorem singleton (valid : Valid a p) (owner : Owns a p w i) : live a p w = [i] := by
  rcases valid w with h | ⟨_, j, unique⟩
  · exact False.elim (h.2 i owner)
  obtain rfl := (unique i).mp owner
  have indices : (List.finRange k).Nodup := by
    rw [List.Nodup, List.pairwise_iff_getElem]
    intro r s _ _ lt
    simp only [List.getElem_finRange]
    exact fun eq => (Nat.ne_of_lt lt) (congrArg Fin.val eq)
  have nodup : (live a p w).Nodup := indices.filter _
  have mem := live_iff.mpr owner
  have only : ∀ j ∈ live a p w, j = i := fun j h => (unique j).mp (live_iff.mp h)
  generalize live a p w = xs at *
  cases xs with
  | nil => simp at mem
  | cons j js =>
    obtain rfl := only j (by simp)
    have first := (List.nodup_cons.mp nodup).1
    have rest : js = [] := List.eq_nil_iff_forall_not_mem.mpr fun l h =>
      first ((only l (by simp [h])) ▸ h)
    rw [rest]

private theorem same_live (eq : ∀ j, Owns a p w j ↔ Owns a q w j) :
    live a p w = live a q w := by
  apply List.filter_congr
  intro j _
  apply Bool.eq_iff_iff.mpr
  simpa [Owns] using eq j

private theorem empty (valid : Valid a p) (stable : Stable (p.slots w)) : live a p w = [] := by
  rcases valid w with h | h
  · exact List.eq_nil_iff_forall_not_mem.mpr fun j mem => h.2 j (live_iff.mp mem)
  have bad := h.1
  grind [Reserved, Stable]

private theorem balance (valid : Valid a p) (ok : next a p c = some q) (w : Nat) :
    live a p w ++ grant a w q c =
      (publication a w c).toList.map Prod.fst ++ live a q w := by
  cases c with
  | close =>
    simp [next] at ok
    obtain ⟨_, rfl⟩ := ok
    simp [grant, publication, live]
  | act i op =>
    have valid' := preserves valid ok
    obtain ⟨⟨y, t⟩, h, rfl⟩ := Option.map_eq_some_iff.mp ok
    by_cases target : a i = w
    · subst w
      cases op with
      | claim =>
        simp [move] at h
        obtain ⟨queued, eq⟩ := h
        split at eq
        · rename_i _ reserve
          obtain ⟨rfl, rfl⟩ := Option.some.inj eq
          have old := (Admission.reservation_iff.mp
            (Option.isSome_iff_exists.mpr ⟨t, reserve⟩)).2
          rw [empty valid (w := a i) (by grind [Stable]),
            singleton valid' (i := i) (w := a i) (by simp [Owns, replace])]
          simp [grant, publication, replace]
        · obtain ⟨rfl, rfl⟩ := Option.some.inj eq
          simp [grant, publication, replace]
          apply same_live
          intro j
          by_cases eq : j = i <;> simp [Owns, eq, queued]
      | publish good =>
        simp [move] at h
        obtain ⟨held, rfl, rfl⟩ := h
        rw [singleton valid (i := i) ⟨rfl, held⟩,
          empty valid' (w := a i) (by cases good <;> simp [Stable, replace])]
        simp [grant, publication]
      | _ =>
        simp [grant, publication]
        apply same_live
        intro j
        by_cases eq : j = i
        · subst j
          simp [Owns, replace]
          simp [move] at h
          grind
        · simp [Owns, replace, eq]
    · have eq : live a p w = live a (replace p i (a i) y t) w := by
        apply same_live
        intro j
        by_cases same : j = i <;> simp [Owns, replace, same, target]
      cases op <;> simp [grant, publication, target, eq]

theorem order (valid : Valid a p) (path : run a p cs = some q) (w : Nat) :
    live a p w ++ claims a w p cs =
      (cs.filterMap (publication a w)).map Prod.fst ++ live a q w := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; simp [claims]
  | cons c cs ih =>
    obtain ⟨r, head, rest⟩ := Option.bind_eq_some_iff.mp path
    have first := balance valid head w
    have tail := ih (preserves valid head) rest
    simp only [claims, head, ← List.append_assoc, first]
    rw [List.append_assoc, tail]
    cases e : publication a w c <;> simp [e]

theorem in_order (path : run a {} cs = some p) (w : Nat) :
    claims a w {} cs = (cs.filterMap (publication a w)).map Prod.fst ++ live a p w := by
  have start : Valid a {} := by simp [Valid, Stable, Owns]
  have h := order start path w
  rwa [empty start (w := w) (by simp [Stable]), List.nil_append] at h

end HoiminOracle.ManagedEnvironment.Contention
