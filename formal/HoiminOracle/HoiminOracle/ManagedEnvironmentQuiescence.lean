import HoiminOracle.ManagedEnvironmentSampling

namespace HoiminOracle.ManagedEnvironment.Contention.Quiescence

open EnvironmentDisposal.Batch.Bounds (one_slot)

variable {k : Nat} {p q : State k} {a : Fin k → Nat} {i : Fin k}
  {x y : Job} {b : Bool} {s t : Slot} {op : Op} {cs : List (Command k)}

-- A terminal explorer state has no unoffered ticket and no unread
-- result. The cleanup gate has the weaker requirement of zero guards.
def Settled (p : State k) : Prop :=
  p.sealed ∧ ∀ i, ((p.jobs i).phase = .finished ∨ (p.jobs i).phase = .discarded) ∧
    (p.jobs i).waiting = false

theorem terminal (a : Fin k → Nat) (p : State k) :
    (∀ c, next a p c = none) ↔ Settled p := by
  constructor
  · intro stop
    refine ⟨by simpa [next] using stop .close, fun i => ?_⟩
    have wait := stop (.act i .leave)
    simp [next, move] at wait
    refine ⟨?_, wait⟩
    cases phase : (p.jobs i).phase with
    | free => simpa [next, move, phase] using stop (.act i .submit)
    | submitted => simpa [next, move, phase] using stop (.act i .poll)
    | queued =>
      have denied := unavailable (b := p.sealed) (s := p.slots (a i)) phase
        (.inl (by simpa [next] using stop .close))
      simpa [next, denied] using stop (.act i .claim)
    | holding => simpa [next, move, phase] using stop (.act i (.publish true))
    | returning => simpa [next, move, phase] using stop (.act i .release)
    | finished | discarded => simp
  · rintro ⟨closed, done⟩ c
    cases c with
    | close => simp [next, closed]
    | act i op =>
      obtain ⟨phase, wait⟩ := done i
      rcases phase with h | h <;> cases op <;> simp [next, move, h, wait]

theorem terminal_with_losses (a : Fin k → Nat) (m : Interruption.Model k) :
    (∀ x, Interruption.advance a m x = none) ↔ Settled m.raw := by
  constructor
  · intro stop
    apply (terminal a _).mp
    intro c
    simpa [Interruption.advance] using stop (.normal c)
  · intro endState x
    cases x with
    | normal c => simp [Interruption.advance, (terminal a _).mpr endState c]
    | interrupt i =>
      rcases (endState.2 i).1 with h | h <;> simp [Interruption.advance, h]

-- Count steps to zero guards when the pool is sealed. An unpolled
-- future can be discarded, a queued task is refused and must release,
-- a holder must publish and release. An unread result costs nothing.
def due (j : Job) : Nat :=
  match j.phase with
  | .submitted | .returning => 1
  | .queued | .holding => 2
  | _ => 0

def work (p : State k) : Nat :=
  ((List.finRange k).map fun i => due (p.jobs i)).sum

theorem limits (p : State k) : active p ≤ work p ∧ work p ≤ 2 * active p := by
  have localBounds (xs : List (Fin k)) :
      let guards := (xs.map fun i => (p.jobs i).active).count true
      let steps := (xs.map fun i => due (p.jobs i)).sum
      guards ≤ steps ∧ steps ≤ 2 * guards := by
    induction xs with
    | nil => simp
    | cons i xs ih =>
      simp only [List.map_cons, List.sum_cons, List.count_cons]
      cases phase : (p.jobs i).phase <;> simp [Job.active, due, phase] at ih ⊢ <;> omega
  have ids : (List.ofFn fun i => (p.jobs i).active) =
      (List.finRange k).map fun i => (p.jobs i).active := by
    apply List.ext_getElem <;> simp
  unfold active
  rw [ids]
  exact localBounds _

theorem clear (p : State k) : work p = 0 ↔ active p = 0 := by
  have := limits p
  omega

theorem settled_quiet (h : Settled p) : active p = 0 := by
  rw [← clear]
  simp [work, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange]
  intro i
  rcases (h.2 i).1 with eq | eq <;> simp [due, eq]

private theorem account (p : State k) (i : Fin k) (w : Nat) (y : Job) (t : Slot) :
    work (replace p i w y t) + due (p.jobs i) = work p + due y := by
  let q := replace p i w y t
  let f := fun j => due (p.jobs j)
  let g := fun j => due (q.jobs j)
  have other (j : Fin k) (ne : j ≠ i) : f j = g j := by simp [f, g, q, replace, ne]
  have same : g i = due y := by simp [g, q, replace]
  change ((List.finRange k).map g).sum + f i = ((List.finRange k).map f).sum + due y
  rcases Nat.le_total (f i) (g i) with h | h
  · have := one_slot g f i (g i - f i) (by omega) other
    omega
  · have := one_slot f g i (f i - g i) (by omega) (fun j n => (other j n).symm)
    omega

def Ordinary : Command k → Prop
  | .act _ .cancelQueued => False
  | _ => True

private theorem one (h : move b x s op = some (y, t)) (normal : op ≠ .cancelQueued) :
    due x ≤ due y + 1 := by
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨queued, eq⟩ := h
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;> simp [due, queued]
  | leave =>
    simp [move] at h
    obtain ⟨_, rfl, rfl⟩ := h
    cases phase : x.phase <;> simp [due, phase]
  | cancelQueued => contradiction
  | _ => simp [move] at h; obtain ⟨phase, rfl, rfl⟩ := h; simp [due, phase]

theorem lower (path : run a p cs = some q) (normal : ∀ c ∈ cs, Ordinary c) :
    work p ≤ cs.length + work q := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; simp
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp path
    have tail := ih rest (fun e mem => normal e (by simp [mem]))
    rw [List.length_cons]
    suffices work p ≤ work u + 1 by omega
    cases c with
    | close => simp [next] at head; obtain ⟨_, rfl⟩ := head; simp [work]
    | act i op =>
      obtain ⟨⟨y, t⟩, h, rfl⟩ := Option.map_eq_some_iff.mp head
      change work p ≤ work (replace p i (a i) y t) + 1
      have paid := account p i (a i) y t
      have delta := one h (by rintro rfl; exact normal _ (List.mem_cons_self ..))
      omega

-- An ordinary suffix can use any supplied result for each outstanding
-- owner. No caller needs to read a result to make the guard disappear.
def Release (result : Fin k → Bool) : Command k → Prop
  | .act _ .leave | .act _ .claim | .act _ .release => True
  | .act i (.publish ok) => ok = result i
  | _ => False

private theorem local_step (result : Fin k → Bool) (i : Fin k)
    (well : x.Well) (busy : due x ≠ 0) (s : Slot) :
    ∃ op y t, move true x s op = some (y, t) ∧ Release result (.act i op) ∧
      due y + 1 = due x := by
  cases h : x.phase with
  | submitted =>
    have wait := well.1 h
    refine ⟨.leave, { x with phase := .discarded, waiting := false }, s,
      by simp [move, h, wait], trivial, by simp [due, h]⟩
  | queued =>
    exact ⟨.claim, _, _, unavailable h (.inl rfl), trivial, by simp [due, h]⟩
  | holding =>
    exact ⟨.publish (result i),
      { x with phase := .returning, reply := if result i then .reusable else .retired },
      if result i then .dirty else .retired, by simp [move, h], rfl, by simp [due, h]⟩
  | returning =>
    exact ⟨.release, { x with phase := .finished }, s, by simp [move, h],
      trivial, by simp [due, h]⟩
  | _ => simp [due, h] at busy

private theorem advance (a : Fin k → Nat) (result : Fin k → Bool) (closed : p.sealed)
    (well : ∀ i, (p.jobs i).Well) (busy : work p ≠ 0) :
    ∃ c q, next a p c = some q ∧ Release result c ∧ q.sealed ∧ work q + 1 = work p := by
  simp [work, List.sum_eq_zero_iff_forall_eq_nat, List.mem_finRange] at busy
  obtain ⟨i, live⟩ := busy
  obtain ⟨op, y, t, h, good, dec⟩ := local_step result i (well i) live (p.slots (a i))
  refine ⟨.act i op, replace p i (a i) y t, by simp [next, closed, h], good, closed, ?_⟩
  have paid := account p i (a i) y t
  omega

theorem settle {p : State k} (a : Fin k → Nat) (result : Fin k → Bool) (closed : p.sealed)
    (well : ∀ i, (p.jobs i).Well) :
    ∃ cs q, run a p cs = some q ∧ (∀ c ∈ cs, Release result c) ∧
      q.sealed ∧ active q = 0 ∧ cs.length = work p := by
  by_cases done : work p = 0
  · exact ⟨[], p, rfl, by simp, closed, (clear p).mp done, done.symm⟩
  obtain ⟨c, u, first, allowed, sealed, dec⟩ := advance a result closed well done
  have ok := well_run (a := a) (cs := [c]) well (q := u) (by simp [run, first])
  obtain ⟨cs, q, path, released, stop, quiet, length⟩ := settle a result sealed ok
  exact ⟨c :: cs, q, by simp [run, first, path], List.forall_mem_cons.mpr ⟨allowed, released⟩, stop,
    quiet, by simp [length, dec]⟩
termination_by work p

theorem shortest (path : run a p cs = some q) (normal : ∀ c ∈ cs, Ordinary c)
    (quiet : active q = 0) : work p ≤ cs.length := by
  simpa [(clear q).mpr quiet] using lower path normal

theorem no_insertions {result : Fin k → Bool} (ok : ∀ c ∈ cs, Release result c) :
    cs.flatMap insert = [] ∧ ∀ c ∈ cs, Ordinary c := by
  have both (c : Command k) (h : Release result c) : insert c = [] ∧ Ordinary c := by
    cases c with
    | close => contradiction
    | act i op => cases op <;> simp [Release, insert, Ordinary] at *
  exact ⟨List.flatMap_eq_nil_iff.mpr (fun c mem => (both _ (ok c mem)).1),
    fun c mem => (both _ (ok c mem)).2⟩

-- Apply the shortest update sequence even if an earlier task was lost.
-- Quiet outer registrations alone do not discharge missing process or
-- output evidence. Additional tickets model those independent facts.
theorem funded {m : Interruption.Model k} {xs : List (Interruption.Input k)}
    (past : Interruption.execute a {} xs = some m) (closed : m.raw.sealed)
    (result : Fin k → Bool) :
    ∃ cs q, run a m.raw cs = some q ∧
      Interruption.execute a m (cs.map Interruption.Input.normal) = some { m with raw := q } ∧
      cs.flatMap insert = [] ∧ (∀ c ∈ cs, Ordinary c) ∧ (∀ c ∈ cs, Release result c) ∧
      cs.length = work m.raw ∧ active q = 0 ∧
      ∀ (n now deadline : Nat) (r : Drain.Reads) (extra : List DispatchRegistration.Ticket),
        r.lifecycle.tickets = (frame q).tickets ++ extra → Drain.Ordered r →
        (Drain.submits n (snapshot n (Interruption.view { m with raw := q })) r now deadline ↔
          now < deadline ∧ (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧
            ∃ w, w < n ∧ m.raw.slots w ≠ .unused) := by
  obtain ⟨path, intact⟩ := Interruption.from_empty past
  have well : ∀ i, (m.raw.jobs i).Well := well_formed (p := Interruption.view m) path
  obtain ⟨cs, q, stages, ok, stop, done, size⟩ := settle a result closed well
  have tail := Interruption.normal_path (p := m) stages
  have future := Interruption.append_execute past tail
  obtain ⟨halt, normal⟩ := no_insertions ok
  refine ⟨cs, q, stages, tail, halt, normal, ok, size, done, ?_⟩
  intro n now deadline r extra first ordered
  have same := (Interruption.refinement intact (reachable path) tail).1
  have unchanged (w : Nat) : q.slots w = .unused ↔ m.raw.slots w = .unused := by
    exact (Interruption.same_handle future w).symm.trans
      ((same_handles path closed same w).trans (Interruption.same_handle past w))
  rw [Interruption.submission future stop (extra := extra) first ordered]
  simp [done, unchanged]

-- The same sealed one-ticket state can take two ordinary commands or
-- a single task loss. The latter is not an ordinary return.
theorem loss_shortcut :
    let a : Fin 1 → Nat := fun _ => 0
    let before := [Interruption.Input.normal (.act 0 .submit), .normal (.act 0 .poll),
      .normal (.act 0 .claim), .normal .close]
    ∃ m q, Interruption.execute a {} before = some m ∧ work m.raw = 2 ∧
      Interruption.execute a m [.interrupt 0] = some q ∧ active q.raw = 0 ∧
      q.raw.slots 0 = .creating ∧ q.lost 0 := by
  exact ⟨_, _, rfl, rfl, rfl, rfl, rfl, rfl⟩

end HoiminOracle.ManagedEnvironment.Contention.Quiescence
