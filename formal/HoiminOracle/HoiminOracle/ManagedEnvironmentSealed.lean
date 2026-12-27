import HoiminOracle.ManagedEnvironmentCoverage

namespace HoiminOracle.ManagedEnvironment.Contention

variable {k n : Nat} {a : Fin k → Nat} {p q u : State k} {cs ds : List (Command k)}
  {c : Command k} {r : Drain.Reads} {extra : List DispatchRegistration.Ticket}
  {now deadline : Nat}

theorem append_run (h : run a p cs = some q) (g : run a q ds = some u) :
    run a p (cs ++ ds) = some u := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj h; exact g
  | cons c cs ih =>
    obtain ⟨v, head, rest⟩ := Option.bind_eq_some_iff.mp h
    simp [run, head, ih rest]

-- An existing owner can publish after seal. A worker that had no
-- handle at seal cannot acquire one, even from an older registration.
def After (x y : Slot) : Prop :=
  y = x ∨ (Reserved x ∧ (y = .dirty ∨ y = .retired))

private theorem sealed_step (v : Valid a p) (closed : p.sealed) (h : next a p c = some q) :
    q.sealed ∧ ∀ w, After (p.slots w) (q.slots w) := by
  cases c with
  | close => simp [next, closed] at h
  | act i op =>
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    refine ⟨closed, fun w => ?_⟩
    by_cases same : w = a i
    · subst w
      simp only [replace, ite_true]
      cases op with
      | claim =>
        have queued : (p.jobs i).phase = .queued := by
          have m := ok
          simp [move] at m
          exact m.1
        rw [unavailable queued (.inl closed)] at ok
        obtain ⟨rfl, rfl⟩ := Option.some.inj ok
        exact .inl rfl
      | publish good =>
        simp [move] at ok
        obtain ⟨held, rfl, rfl⟩ := ok
        rcases v (a i) with quiet | busy
        · exact False.elim (quiet.2 i ⟨rfl, held⟩)
        exact .inr ⟨busy.1, by cases good <;> simp⟩
      | _ => simp [move] at ok; grind [After]
    · simp [replace, same, After]

theorem after_seal (v : Valid a p) (closed : p.sealed) (h : run a p cs = some q) :
    q.sealed ∧ ∀ w, After (p.slots w) (q.slots w) := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj h; exact ⟨closed, fun _ => .inl rfl⟩
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨stop, step⟩ := sealed_step v closed head
    obtain ⟨last, tail⟩ := ih (preserves v head) stop rest
    refine ⟨last, fun w => ?_⟩
    specialize step w
    specialize tail w
    grind [After, Reserved]

theorem same_handles (path : run a {} cs = some p) (closed : p.sealed)
    (later : run a p ds = some q) (w : Nat) :
    q.slots w = .unused ↔ p.slots w = .unused := by
  have h := (after_seal (reachable path) closed later).2 w
  grind [After, Reserved]

-- Authorization inspects the registry after the loads. A reservation
-- still present then was already covered at the first load. This
-- argument does not require the registry to stand still while polling.
theorem later_submission (path : run a {} cs = some p) (closed : p.sealed)
    (later : run a p ds = some q)
    (first : r.lifecycle.tickets = (frame p).tickets ++ extra) (ordered : Drain.Ordered r) :
    Drain.submits n (snapshot n q) r now deadline ↔
      now < deadline ∧ active p = 0 ∧
      (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧
      ∃ w, w < n ∧ p.slots w ≠ .unused := by
  obtain ⟨last, changes⟩ := after_seal (reachable path) closed later
  have held : Drain.Tracked n (snapshot n q) r.lifecycle := by
    obtain ⟨owners, coverage⟩ := tracked (n := n) path first
    refine ⟨owners, fun w hw busy => coverage w hw ?_⟩
    change Pool.busy (q.slots w) at busy
    change Pool.busy (p.slots w)
    rcases changes w with same | ⟨_, dirty | retired⟩
    · rwa [same] at busy
    · simp [dirty, Pool.busy] at busy
    · simp [retired, Pool.busy] at busy
  have auth := Drain.authorize_valid_iff (now := now) (deadline := deadline) (counted n q)
    (by simp [snapshot, last]) held ordered
  rw [Drain.submits_of_table auth (fun ok => table (append_run path later) ok), ← clear_iff]
  simp [Drain.Clear, first, forall_and, or_imp, and_assoc, snapshot, same_handles path closed later]

-- A segment is any interleaving after dispatch has stopped. Requests
-- submitted earlier can still attempt a claim and observe the seal.
def Segment (a : Fin k → Nat) (p q : State k) : Prop :=
  ∃ cs, run a p cs = some q ∧ cs.flatMap insert = []

theorem sampled {b d e : State k} (path : run a {} cs = some p) (closed : p.sealed)
    (ab : Segment a p b) (bc : Segment a b u) (cd : Segment a u d) (de : Segment a d e) :
    let reads : Drain.Reads := ⟨frame p, frame b, frame u, frame d, frame e⟩
    Drain.submits n (snapshot n e) reads now deadline ↔
      now < deadline ∧ active p = 0 ∧ ∃ w, w < n ∧ p.slots w ≠ .unused := by
  obtain ⟨_, a₁, h₁⟩ := ab
  obtain ⟨_, a₂, h₂⟩ := bc
  obtain ⟨_, a₃, h₃⟩ := cd
  obtain ⟨_, a₄, h₄⟩ := de
  have w₁ := well_formed path
  have w₂ := well_run w₁ a₁
  have w₃ := well_run w₂ a₂
  have w₄ := well_run w₃ a₃
  let reads : Drain.Reads := ⟨frame p, frame b, frame u, frame d, frame e⟩
  have ordered : Drain.Ordered reads :=
    ⟨gap w₁ a₁ h₁, gap w₂ a₂ h₂, gap w₃ a₃ h₃, gap w₄ a₄ h₄⟩
  have later := append_run a₁ (append_run a₂ (append_run a₃ a₄))
  simpa using later_submission (n := n) (now := now) (deadline := deadline)
    (extra := []) path closed later (List.append_nil _).symm ordered

end HoiminOracle.ManagedEnvironment.Contention
