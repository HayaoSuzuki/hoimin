import HoiminOracle.ManagedEnvironmentInterruption
import HoiminOracle.ManagedEnvironmentSerialization

namespace HoiminOracle.ManagedEnvironment.Contention

-- Quint reconstructs the registry from ticket replies. It cannot rely
-- on the most recent waiter, which might belong to an older request.
variable {k : Nat}

def Reports (a : Fin k → Nat) (p : State k) (w : Nat) (r : Reply) (i : Fin k) :=
  a i = w ∧ (p.jobs i).reply = r

def Accounted (a : Fin k → Nat) (p : State k) (w : Nat) :=
  ((∀ i, ¬ Reports a p w .retired i) ∧ prior (p.slots w) ≠ .retired ∧
    ((∃ i, Reports a p w .reusable i) ↔ prior (p.slots w) = .dirty)) ∨
  ((∃ i, ∀ j, Reports a p w .retired j ↔ j = i) ∧ prior (p.slots w) = .retired)

variable {a : Fin k → Nat} {p q : State k} {w : Nat} {i : Fin k} {c : Command k}
  {cs : List (Command k)} {s t : Slot} {x y : Job} {op : Op} {b : Bool} {r : Reply}

private theorem no_change (well : x.Well) (h : move b x s op = some (y, t))
    (skip : ∀ ok, op ≠ .publish ok) (label : r = .reusable ∨ r = .retired) :
    y.reply = r ↔ x.reply = r := by
  cases op with
  | publish ok => exact False.elim (skip ok rfl)
  | claim =>
    simp [move] at h
    obtain ⟨queued, eq⟩ := h
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;> simp <;> grind [Job.Well]
  | _ => simp [move] at h; grind [Job.Well]

private theorem unchanged (well : ∀ i, (p.jobs i).Well) (h : next a p c = some q)
    (no : publication a w c = none) (label : r = .reusable ∨ r = .retired) :
    Reports a q w r = Reports a p w r := by
  funext j
  apply propext
  cases c with
  | close =>
    simp [next] at h
    obtain ⟨_, rfl⟩ := h
    rfl
  | act i op =>
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    by_cases target : a j = w
    · by_cases same : j = i
      · subst j
        have skip : ∀ good, op ≠ .publish good := by
          rintro good rfl
          simp [publication, target] at no
        simpa [Reports, replace, target] using no_change (well i) ok skip label
      · simp [Reports, replace, same]
    · simp [Reports, target]

private theorem record (valid : Valid a p) (well : ∀ i, (p.jobs i).Well)
    (before : Accounted a p w) (h : next a p c = some q) : Accounted a q w := by
  cases event : publication a w c with
  | none =>
    unfold Accounted
    rw [no_publication h event, unchanged (r := .reusable) well h event (.inl rfl),
      unchanged (r := .retired) well h event (.inr rfl)]
    exact before
  | some result =>
    unfold publication at event
    split at event <;> try contradiction
    rename_i _ j good
    simp at event
    obtain ⟨rfl, rfl⟩ := event
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    simp [move] at ok
    obtain ⟨held, rfl, rfl⟩ := ok
    have clear : ∀ i, ¬ Reports a p (a j) .retired i := by
      rcases before with good | bad
      · exact good.1
      rcases valid (a j) with quiet | busy
      · exact False.elim (quiet.2 j ⟨rfl, held⟩)
      rcases busy.1 with eq | eq <;> simp [eq, prior] at bad
    cases good with
    | false =>
      right
      refine ⟨⟨j, fun i => ?_⟩, by simp [replace, prior]⟩
      by_cases eq : i = j
      · simp [eq, Reports, replace]
      · simpa [eq, Reports, replace] using clear i
    | true =>
      left
      refine ⟨fun i => ?_, by simp [replace, prior], iff_of_true
        ⟨j, by simp [Reports, replace]⟩ (by simp [replace, prior])⟩
      by_cases eq : i = j
      · simp [eq, Reports, replace]
      · simpa [eq, Reports, replace] using clear i

private theorem records (valid : Valid a p) (well : ∀ i, (p.jobs i).Well)
    (before : Accounted a p w) (path : run a p cs = some q) : Accounted a q w := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; exact before
  | cons c cs ih =>
    obtain ⟨_, h, rest⟩ := Option.bind_eq_some_iff.mp path
    exact ih (preserves valid h) (well_run (a := a) (cs := [c]) well (by simp [run, h]))
      (record valid well before h) rest

theorem accounted (path : run a {} cs = some p) (w : Nat) : Accounted a p w :=
  records (by simp [Valid, Stable, Owns]) (by simp [Job.Well])
    (by simp [Accounted, Reports, prior]) path

theorem only_retirement (path : run a {} cs = some p) {j : Fin k}
    (first : Reports a p w .retired i) (second : Reports a p w .retired j) : i = j := by
  rcases accounted path w with clear | ⟨⟨l, unique⟩, _⟩
  · exact False.elim (clear.1 i first)
  exact ((unique i).mp first).trans ((unique j).mp second).symm

def replied (a : Fin k → Nat) (p : State k) (w : Nat) (r : Reply) : Bool :=
  (List.finRange k).any fun i => a i == w && (p.jobs i).reply == r

-- Uses only jobs and the immutable worker assignment.
def reconstruct (a : Fin k → Nat) (p : State k) (w : Nat) : Slot :=
  if replied a p w .retired then .retired
  else if live a p w ≠ [] then
    if replied a p w .reusable then .resetting else .creating
  else if replied a p w .reusable then .dirty else .unused

theorem replied_iff : replied a p w r ↔ ∃ i, Reports a p w r i := by
  simp [replied, Reports, List.any_eq_true]

theorem readback (path : run a {} cs = some p) (w : Nat) :
    reconstruct a p w = p.slots w := by
  unfold reconstruct
  rcases accounted path w with ⟨no, openSlot, yes⟩ | ⟨⟨i, unique⟩, gone⟩
  · have missing : ¬ replied a p w .retired := by simp [replied_iff, no]
    rw [ite_eq_right missing]
    simp only [replied_iff, yes]
    rcases reachable path w with quiet | ⟨busy, i, unique⟩
    · have empty : live a p w = [] :=
        List.eq_nil_iff_forall_not_mem.mpr fun j mem => quiet.2 j (live_iff.mp mem)
      rcases quiet.1 with eq | eq | eq <;> simp [empty, eq, prior] at openSlot ⊢
    · rw [singleton (reachable path) ((unique i).mpr rfl)]
      rcases busy with eq | eq <;> simp [eq, prior]
  · rw [ite_eq_left (replied_iff.mpr ⟨i, (unique i).mpr rfl⟩)]
    cases e : p.slots w <;> simp [e, prior] at gone ⊢

-- Reconstructing the raw state after a lost write gives the effective
-- lease. The raw reserved marker alone cannot distinguish the two.
theorem readback_after_loss {xs : List (Interruption.Input k)} {m : Interruption.Model k}
    (path : Interruption.execute a {} xs = some m) (w : Nat) :
    reconstruct a m.raw w = Interruption.effective (m.lost w) (m.raw.slots w) :=
  readback (Interruption.from_empty path).1 w

end HoiminOracle.ManagedEnvironment.Contention
