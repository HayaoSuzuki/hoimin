import HoiminOracle.ManagedEnvironmentReadback

namespace HoiminOracle.ManagedEnvironment.Contention

-- A ticket owns its claim from reserve onward, even when the caller
-- has already left. A rejection never assigns it a handle.
def Job.claimed (j : Job) : Nat :=
  if j.phase = .holding ∨ j.reply = .reusable ∨ j.reply = .retired then 1 else 0

variable {k : Nat} {a : Fin k → Nat} {p q : State k} {w : Nat} {i : Fin k}
  {c : Command k} {cs : List (Command k)} {x y : Job} {s t : Slot} {op : Op} {b : Bool}

private theorem increment (well : x.Well) (h : move b x s op = some (y, t)) :
    x.claimed + (if op = .claim ∧ y.phase = .holding then 1 else 0) = y.claimed := by
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨queued, eq⟩ := h
    have none : x.reply = .pending := by grind [Job.Well]
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;>
      simp [Job.claimed, queued, none]
  | publish ok =>
    simp [move] at h
    obtain ⟨held, rfl, rfl⟩ := h
    cases ok <;> simp [Job.claimed, held]
  | _ => simp [move] at h; grind [Job.claimed, Job.Well]

def credit (a : Fin k → Nat) (p : State k) (w : Nat) (i : Fin k) :=
  if a i = w then (p.jobs i).claimed else 0

private theorem one_claim (well : ∀ j, (p.jobs j).Well) (ok : next a p c = some q) :
    credit a p w i + (grant a w q c).count i = credit a q w i := by
  cases c with
  | close =>
    simp [next] at ok
    obtain ⟨_, rfl⟩ := ok
    simp [credit, grant]
  | act j op =>
    obtain ⟨⟨y, t⟩, move, rfl⟩ := Option.map_eq_some_iff.mp ok
    by_cases same : i = j
    · subst j
      by_cases target : a i = w
      · have delta := increment (well i) move
        cases op <;> simp [credit, grant, target, replace] at delta ⊢ <;> grind
      · cases op <;> simp [credit, grant, target, replace]
    · cases op <;> simp [credit, grant, replace, same] <;> split <;> simp [Ne.symm same]

private theorem balance (well : ∀ j, (p.jobs j).Well) (path : run a p cs = some q) :
    credit a p w i + (claims a w p cs).count i = credit a q w i := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; simp [claims]
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp path
    simp only [claims, head, List.count_append, ← Nat.add_assoc, one_claim well head]
    exact ih (well_run (a := a) (cs := [c]) well (by simp [run, head])) rest

theorem claim_count (path : run a {} cs = some p) (w : Nat) (i : Fin k) :
    (claims a w {} cs).count i = credit a p w i := by
  have start : credit a ({} : State k) w i = 0 := by simp [credit, Job.claimed]
  simpa only [start, Nat.zero_add] using
    balance (w := w) (i := i) (by simp [Job.Well]) path

theorem distinct (path : run a {} cs = some p) (w : Nat) : (claims a w {} cs).Nodup := by
  rw [List.nodup_iff_count]
  intro i
  rw [claim_count path]
  unfold credit Job.claimed
  split
  · split <;> decide
  · decide

theorem attributed (path : run a {} cs = some p) :
    i ∈ claims a w {} cs ↔ Owns a p w i ∨ Reports a p w .reusable i ∨ Reports a p w .retired i := by
  rw [← List.count_pos_iff, claim_count path]
  simp [credit, Job.claimed, Owns, Reports]
  grind

theorem no_handle (path : run a {} cs = some p)
    (refusal : (p.jobs i).reply = .unavailable ∨ (p.jobs i).reply = .unstarted ∨
      (p.jobs i).phase = .discarded) (w : Nat) :
    i ∉ claims a w {} cs := by
  have well := well_formed path i
  rw [attributed path]
  grind [Job.Well, Owns, Reports]

-- A newly allocated handle and its pending destroy request are
-- attributed to the first successful reservation, even if its waiter
-- never receives the result.
def issuer (a : Fin k → Nat) (w : Nat) (cs : List (Command k)) : Option (Fin k) :=
  (claims a w {} cs).head?

theorem unused_iff (path : run a {} cs = some p) :
    issuer a w cs = none ↔ p.slots w = .unused := by
  rw [← readback path]
  have noClaims : issuer a w cs = none ↔ ∀ i, ¬Owns a p w i ∧
      ¬Reports a p w .reusable i ∧ ¬Reports a p w .retired i := by
    simp [issuer, List.eq_nil_iff_forall_not_mem, attributed path, not_or]
  have empty : reconstruct a p w = .unused ↔ live a p w = [] ∧
      ¬ replied a p w .reusable ∧ ¬ replied a p w .retired := by
    unfold reconstruct
    by_cases liveJob : live a p w = [] <;>
      cases r : replied a p w .reusable <;> cases d : replied a p w .retired <;> simp [liveJob]
  rw [noClaims, empty]
  simp [forall_and, List.eq_nil_iff_forall_not_mem, live_iff, replied_iff]

theorem origin_worker (path : run a {} cs = some p) (source : issuer a w cs = some i) :
    a i = w := by
  have mem := List.mem_of_head? source
  rcases (attributed path).mp mem with h | h | h <;> exact h.1

theorem append_claims (path : run a p cs = some q) (ds : List (Command k)) :
    claims a w p (cs ++ ds) = claims a w p cs ++ claims a w q ds := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; simp [claims]
  | cons c cs ih =>
    obtain ⟨_, head, rest⟩ := Option.bind_eq_some_iff.mp path
    simp [claims, head, ih rest]

theorem retained (path : run a {} cs = some p) (source : issuer a w cs = some i)
    (ds : List (Command k)) : issuer a w (cs ++ ds) = some i := by
  simp [issuer, append_claims path, List.head?_append, show (claims a w {} cs).head? = some i from source]

theorem first (path : run a {} cs = some p) (unused : p.slots (a i) = .unused)
    (ok : next a p (.act i .claim) = some q) (held : (q.jobs i).phase = .holding) :
    issuer a (a i) (cs ++ [.act i .claim]) = some i := by
  have empty := (unused_iff path).mpr unused
  simp [issuer] at empty
  simp [issuer, append_claims path, empty, claims, ok, grant, held]

theorem destroy_source {n now deadline : Nat} {r : Drain.Reads} {t : Pool.State}
    {xs : List (Interruption.Input k)} {m : Interruption.Model k}
    (path : Interruption.execute a {} xs = some m)
    (ok : Drain.authorize n (snapshot n (Interruption.view m)) r now deadline = some t)
    (hw : w < n) :
    w ∈ EnvironmentHandoff.ids n t ↔
      ∃ i, issuer a w (xs.flatMap Interruption.encode) = some i ∧ a i = w := by
  have proj := (Interruption.from_empty path).1
  rw [table proj ok w hw, ne_eq, ← unused_iff proj]
  constructor
  · intro existsId
    obtain ⟨j, id⟩ := Option.isSome_iff_exists.mp (Option.isSome_iff_ne_none.mpr existsId)
    exact ⟨j, id, origin_worker proj id⟩
  · rintro ⟨j, id, _⟩
    simp [id]

end HoiminOracle.ManagedEnvironment.Contention
