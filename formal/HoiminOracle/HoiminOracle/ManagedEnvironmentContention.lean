import HoiminOracle.ManagedEnvironmentReuse

namespace HoiminOracle.ManagedEnvironment.Contention

-- One ticket per request. The target worker is immutable, but several
-- tickets may target the same worker. A claim is the lock acquisition,
-- independently of registration, first poll and caller observation.
inductive Phase where
  | free | submitted | queued | holding | returning | finished | discarded
  deriving DecidableEq, Repr

inductive Reply where
  | pending | unavailable | reusable | retired | unstarted
  deriving DecidableEq, Repr

structure Job where
  phase : Phase := .free
  waiting : Bool := false
  reply : Reply := .pending
  deriving DecidableEq, Repr

structure State (k : Nat) where
  jobs : Fin k → Job := fun _ => {}
  slots : Nat → Slot := fun _ => .unused
  sealed : Bool := false

inductive Op where
  | submit | poll | leave | cancelQueued | claim | publish (reusable : Bool) | release
  deriving DecidableEq, Repr

inductive Command (k : Nat) where
  | act (i : Fin k) (op : Op)
  | close
  deriving DecidableEq, Repr

-- No owner test at publication. Rust writes the worker's state directly,
-- relying on exclusivity from reserve until that write.
def move (closed : Bool) (j : Job) (s : Slot) : Op → Option (Job × Slot)
  | .submit =>
    if j.phase = .free then some (⟨.submitted, true, .pending⟩, s) else none
  | .poll =>
    if j.phase = .submitted then some ({ j with phase := .queued }, s) else none
  | .leave =>
    if j.waiting then
      let phase := if j.phase = .submitted then Phase.discarded else j.phase
      some ({ j with phase, waiting := false }, s)
    else none
  | .cancelQueued =>
    if j.phase = .queued then some ({ j with phase := .finished, reply := .unstarted }, s)
    else none
  | .claim =>
    if j.phase = .queued then
      match Admission.reserve s closed with
      | some t => some ({ j with phase := .holding }, t)
      | none => some ({ j with phase := .returning, reply := .unavailable }, s)
    else none
  | .publish ok =>
    if j.phase = .holding then
      some ({ j with phase := .returning, reply := if ok then .reusable else .retired },
        if ok then .dirty else .retired)
    else none
  | .release =>
    if j.phase = .returning then some ({ j with phase := .finished }, s) else none

variable {k : Nat}

def replace (p : State k) (i : Fin k) (w : Nat) (j : Job) (s : Slot) : State k :=
  { p with jobs := fun h => if h = i then j else p.jobs h
           slots := fun v => if v = w then s else p.slots v }

def next (a : Fin k → Nat) (p : State k) : Command k → Option (State k)
  | .close => if p.sealed then none else some { p with sealed := true }
  | .act i op =>
    (move p.sealed (p.jobs i) (p.slots (a i)) op).map fun (j, s) => replace p i (a i) j s

def run (a : Fin k → Nat) (p : State k) : List (Command k) → Option (State k)
  | [] => some p
  | c :: cs => (next a p c).bind fun q => run a q cs

def Stable (s : Slot) : Prop := s = .unused ∨ s = .dirty ∨ s = .retired
def Reserved (s : Slot) : Prop := s = .creating ∨ s = .resetting

def Owns (a : Fin k → Nat) (p : State k) (w : Nat) (i : Fin k) : Prop :=
  a i = w ∧ (p.jobs i).phase = .holding

def Valid (a : Fin k → Nat) (p : State k) : Prop :=
  ∀ w, (Stable (p.slots w) ∧ ∀ i, ¬ Owns a p w i) ∨
    (Reserved (p.slots w) ∧ ∃ i, ∀ j, Owns a p w j ↔ j = i)

variable {a : Fin k → Nat} {p q : State k} {i l : Fin k} {w : Nat}
  {s t : Slot} {x y : Job} {op : Op} {b : Bool} {c : Command k} {cs : List (Command k)}

theorem winner :
    (move b x s .claim).any (fun r => r.1.phase == .holding) ↔
      x.phase = .queued ∧ b = false ∧ (s = .unused ∨ s = .dirty) := by
  have h := Admission.reservation_iff (prior := s) (sealed := b)
  cases r : Admission.reserve s b <;> simp [move, r] at h ⊢ <;> split <;> simp_all

-- Losing the owned future before reserve drops the guard without
-- taking a handle or spending the permission to reset an old one.
theorem unstarted (queued : (p.jobs i).phase = .queued)
    (h : next a p (.act i .cancelQueued) = some q) :
    q.slots = p.slots ∧ q.sealed = p.sealed ∧
      (q.jobs i).phase = .finished ∧ (q.jobs i).reply = .unstarted := by
  simp [next, move, queued] at h
  subst q
  simp [replace]
  funext w
  by_cases same : w = a i <;> simp [same]

theorem unavailable (queued : x.phase = .queued)
    (denied : b = true ∨ Reserved s ∨ s = .retired) :
    move b x s .claim = some ({ x with phase := .returning, reply := .unavailable }, s) := by
  have h := Admission.reservation_iff (prior := s) (sealed := b)
  cases r : Admission.reserve s b <;> simp [move, queued, r] at h ⊢
  grind [Reserved]

private theorem effect (h : move b x s op = some (y, t)) :
    (s = t ∧ (x.phase = .holding ↔ y.phase = .holding)) ∨
    (Stable s ∧ x.phase ≠ .holding ∧ y.phase = .holding ∧ Reserved t) ∨
    (x.phase = .holding ∧ y.phase ≠ .holding ∧ Stable t) := by
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨queued, eq⟩ := h
    split at eq
    · rename_i u r
      obtain ⟨rfl, rfl⟩ := Option.some.inj eq
      have hr := Admission.reservation_iff.mp (Option.isSome_iff_exists.mpr ⟨t, r⟩)
      obtain ⟨rfl, rfl | rfl⟩ := hr <;> simp [Admission.reserve, step] at r <;>
        simp [queued, ← r, Stable, Reserved]
    · obtain ⟨rfl, rfl⟩ := Option.some.inj eq
      simp [queued]
  | publish ok =>
    cases ok <;> simp [move] at h <;> obtain ⟨held, rfl, rfl⟩ := h <;> simp [held, Stable]
  | _ => simp [move] at h <;> grind

private theorem other (different : w ≠ a i) :
    Owns a (replace p i (a i) y t) w l ↔ Owns a p w l := by
  by_cases same : l = i <;> simp [Owns, replace, same, Ne.symm different]

private theorem same (sameStatus : (p.jobs i).phase = .holding ↔ y.phase = .holding) :
    Owns a (replace p i (a i) y t) w l ↔ Owns a p w l := by
  by_cases eq : l = i <;> simp [Owns, replace, eq, sameStatus]

private theorem change (valid : Valid a p)
    (ok : move p.sealed (p.jobs i) (p.slots (a i)) op = some (y, t)) :
    Valid a (replace p i (a i) y t) := by
  intro w
  by_cases target : w = a i
  · subst w
    obtain ⟨eq, unchanged⟩ | ⟨stable, _, now, busy⟩ | ⟨held, left, settled⟩ := effect ok
    · simp only [same unchanged]
      simp only [replace, ite_true, ← eq]
      exact valid (a i)
    · right
      refine ⟨by simpa [replace] using busy, i, fun l => ?_⟩
      have empty : ∀ j, ¬ Owns a p (a i) j := by
        rcases valid (a i) with h | h
        · exact h.2
        · have bad := h.1
          grind [Stable, Reserved]
      by_cases eq : l = i
      · simp [Owns, replace, eq, now]
      · simpa [Owns, replace, eq] using empty l
    · left
      refine ⟨by simpa [replace] using settled, fun l => ?_⟩
      have owner : Owns a p (a i) i := ⟨rfl, held⟩
      rcases valid (a i) with h | ⟨_, j, unique⟩
      · exact False.elim (h.2 i owner)
      obtain rfl := (unique i).mp owner
      by_cases eq : l = i
      · simp [Owns, replace, eq, left]
      · simpa [Owns, replace, eq] using mt (unique l).mp eq
  · simp only [other target]
    simp only [replace, ite_eq_right target]
    exact valid w

theorem preserves (valid : Valid a p) (ok : next a p c = some q) : Valid a q := by
  cases c with
  | close =>
    simp [next] at ok
    obtain ⟨_, rfl⟩ := ok
    exact valid
  | act i op =>
    obtain ⟨⟨j, s⟩, h, rfl⟩ := Option.map_eq_some_iff.mp ok
    exact change valid h

theorem valid_run (valid : Valid a p) (path : run a p cs = some q) : Valid a q := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; exact valid
  | cons c cs ih =>
    obtain ⟨_, h, rest⟩ := Option.bind_eq_some_iff.mp path
    exact ih (preserves valid h) rest

theorem reachable (path : run a {} cs = some p) : Valid a p :=
  valid_run (by simp [Valid, Stable, Owns]) path

theorem exclusive (path : run a {} cs = some p)
    (first : Owns a p w i) (second : Owns a p w l) : i = l := by
  rcases reachable path w with h | ⟨_, j, unique⟩
  · exact False.elim (h.2 i first)
  exact ((unique i).mp first).trans ((unique l).mp second).symm

end HoiminOracle.ManagedEnvironment.Contention
