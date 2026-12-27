import HoiminOracle.ManagedEnvironmentModel

namespace HoiminOracle.ManagedEnvironment.Pool

-- Count managed reservations from reserve through test completion or reap.
-- Process and output evidence also covers work outside this projection.
structure State where
  gate : Gate := .accepting
  slots : Nat → Slot := fun _ => .unused
  active : Nat := 0

inductive Command where
  | worker (id : Nat) (event : Event)
  | stop
  | drain (reaped output : Bool)
  deriving DecidableEq, Repr

def busy : Slot → Bool
  | .creating | .resetting | .ready | .running => true
  | _ => false

def release (e : Event) : Bool := e.returned || e == .failed || e == .reaped

def activity (count : Nat) (e : Event) : Nat :=
  if e == .create || e == .reset then count + 1
  else if release e then count - 1 else count

def update (p : State) (w : Nat) (e : Event) (d : Slot) : State :=
  { gate := if e = .failed then closeGate p.gate else p.gate
    slots := fun i => if i = w then d else p.slots i
    active := activity p.active e }

-- Only changes of state are recorded. A refused certificate leaves the
-- closed pool available for another observation. A failed hook seals it.
def next (n : Nat) (p : State) : Command → Option State
  | .worker w e =>
    if w < n then (step p.gate (p.slots w) e).map (update p w e) else none
  | .stop =>
    if p.gate = .accepting then some { p with gate := .closed } else none
  | .drain r o =>
    if p.gate = .closed ∧ certify p.gate p.active r o = .drained then
      some { p with gate := .drained }
    else none

def run (n : Nat) (p : State) : List Command → Option State
  | [] => some p
  | c :: cs => (next n p c).bind fun q => run n q cs

theorem append_run {p q r : State} {xs ys : List Command}
    (h : run n p xs = some q) (g : run n q ys = some r) :
    run n p (xs ++ ys) = some r := by
  induction xs generalizing p with
  | nil => simp [run] at h; exact h.symm ▸ g
  | cons x xs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    simp [run, first, ih rest]

def count (n : Nat) (slots : Nat → Slot) : Nat :=
  (List.range n).countP fun i => busy (slots i)

def Valid (n : Nat) (p : State) : Prop :=
  count n p.slots = p.active ∧ (p.gate = .drained → p.active = 0)

variable {n w : Nat} {p q : State} {c : Command} {e : Event} {d : Slot}

-- Replacing one slot changes exactly its contribution to the count.
private theorem replace_count (ids : List Nat) (unique : ids.Nodup) (hw : w ∈ ids)
    (slots : Nat → Slot) (d : Slot) :
    ids.countP (fun i => busy (if i = w then d else slots i)) +
        (if busy (slots w) then 1 else 0) =
    ids.countP (fun i => busy (slots i)) + (if busy d then 1 else 0) := by
  induction ids with
  | nil => simp at hw
  | cons i ids ih =>
    obtain ⟨fresh, distinct⟩ := List.nodup_cons.mp unique
    rw [List.countP_cons, List.countP_cons]
    by_cases h : i = w
    · subst i
      have same : ids.countP (fun j => busy (if j = w then d else slots j)) =
          ids.countP (fun j => busy (slots j)) := by
        apply List.countP_congr
        intro j hj
        simp [show j ≠ w from fun eq => fresh (eq ▸ hj)]
      simp only [same, ite_true]
      omega
    · have rest := ih distinct ((List.mem_cons.mp hw).resolve_left (Ne.symm h))
      simp only [ite_eq_right h]
      omega

private theorem update_valid (h : Valid n p) (hw : w < n)
    (localStep : step p.gate (p.slots w) e = some d) :
    Valid n (update p w e d) := by
  obtain ⟨balance, quiet⟩ := h
  have change := replace_count (List.range n) List.nodup_range (List.mem_range.mpr hw) p.slots d
  change count n (update p w e d).slots + (if busy (p.slots w) then 1 else 0) =
    count n p.slots + (if busy d then 1 else 0) at change
  rw [balance] at change
  unfold step at localStep
  split at localStep <;> simp at localStep <;> subst d <;>
    simp [Valid, busy, update, activity, release, Event.returned, closeGate] at change ⊢ <;> grind

theorem preserves (h : Valid n p) (accepted : next n p c = some q) : Valid n q := by
  cases c with
  | worker w e =>
    simp only [next] at accepted
    split at accepted
    · obtain ⟨d, localStep, rfl⟩ := Option.map_eq_some_iff.mp accepted
      exact update_valid h (by assumption) localStep
    · contradiction
  | stop =>
    simp [next] at accepted
    obtain ⟨_, rfl⟩ := accepted
    exact ⟨h.1, by simp⟩
  | drain r o =>
    simp [next] at accepted
    obtain ⟨⟨closed, cert⟩, rfl⟩ := accepted
    rw [closed, certificate] at cert
    exact ⟨h.1, fun _ => cert.1⟩

variable {cs : List Command}

theorem run_valid (h : Valid n p) (accepted : run n p cs = some q) : Valid n q := by
  induction cs generalizing p with
  | nil => simp [run] at accepted; exact accepted ▸ h
  | cons c cs ih =>
    obtain ⟨r, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    exact ih (preserves h first) rest

theorem reachable (accepted : run n {} cs = some p) : Valid n p :=
  run_valid (by simp [Valid, count, busy]) accepted

def Quiet (n : Nat) (p : State) : Prop := ∀ i, i < n → busy (p.slots i) = false

theorem zero_iff_quiet (h : Valid n p) : p.active = 0 ↔ Quiet n p := by
  rw [← h.1]
  simp [count, Quiet, List.countP_eq_zero]

theorem drain_valid_iff (valid : Valid n p) (r o : Bool) :
    (next n p (.drain r o)).isSome ↔ p.gate = .closed ∧ Quiet n p ∧ r ∧ o := by
  by_cases closed : p.gate = .closed
  · simp [next, closed, certificate, zero_iff_quiet valid]
  · simp [next, closed]

theorem drain_iff (accepted : run n {} cs = some p) (r o : Bool) :
    (next n p (.drain r o)).isSome ↔ p.gate = .closed ∧ Quiet n p ∧ r ∧ o :=
  drain_valid_iff (reachable accepted) r o

theorem destroy_requires_quiet_peers (accepted : run n {} cs = some p)
    (destroy : next n p (.worker w .destroy) = some q) :
    p.gate = .drained ∧ Quiet n p := by
  have valid := reachable accepted
  simp only [next] at destroy
  split at destroy
  · obtain ⟨d, localStep, _⟩ := Option.map_eq_some_iff.mp destroy
    have drained := (destroy_after_drain p.gate (p.slots w) (by simp [localStep])).1
    exact ⟨drained, (zero_iff_quiet valid).mp (valid.2 drained)⟩
  · contradiction

-- Seal and drain cannot reopen a pool, even after further worker events.
theorem stays_closed (closed : p.gate ≠ .accepting) (accepted : run n p cs = some q) :
    q.gate ≠ .accepting := by
  induction cs generalizing p with
  | nil => simp [run] at accepted; exact accepted ▸ closed
  | cons c cs ih =>
    obtain ⟨r, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    apply ih _ rest
    cases c <;> simp [next, closed] at first
    · obtain ⟨_, d, _, rfl⟩ := first
      simp only [update, closeGate]
      grind
    · obtain ⟨_, rfl⟩ := first
      simp

theorem no_new_work (closed : p.gate ≠ .accepting) (accepted : run n p cs = some q)
    (i : Nat) :
    next n q (.worker i .create) = none ∧ next n q (.worker i .reset) = none ∧
    next n q (.worker i .launch) = none := by
  have sealed := stays_closed closed accepted
  cases hg : q.gate <;> simp_all [next, step]

def settles : Command → Bool
  | .worker _ e => release e
  | _ => false

private theorem closed_delta (valid : Valid n p) (closed : p.gate ≠ .accepting)
    (h : next n p c = some q) :
    q.active + (if settles c then 1 else 0) = p.active := by
  cases c <;> simp [next, closed] at h
  · obtain ⟨hw, d, localStep, rfl⟩ := h
    have idle := fun zero => (zero_iff_quiet valid).mp zero _ hw
    unfold step at localStep
    split at localStep <;>
      simp [busy, update, activity, settles, release, Event.returned] at idle localStep ⊢ <;> grind
  · obtain ⟨_, rfl⟩ := h
    simp [settles]

-- A late result consumes the same reservation as a reap. No suffix
-- can consume it twice, even when several peers finish during shutdown.
theorem closed_balance (valid : Valid n p) (closed : p.gate ≠ .accepting)
    (accepted : run n p cs = some q) :
    q.active + cs.countP settles = p.active := by
  induction cs generalizing p with
  | nil => simp [run] at accepted; simp [accepted]
  | cons c cs ih =>
    obtain ⟨r, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    have one : run n p [c] = some r := by simp [run, first]
    have tail := ih (preserves valid first) (stays_closed closed one) rest
    have change := closed_delta valid closed first
    rw [List.countP_cons]
    omega

-- If every active reservation can be reaped and both certificates
-- supplied, there is a drain path of exactly active + 1 commands.
theorem drain_path {p : State} (valid : Valid n p) (closed : p.gate = .closed) :
    ∃ events q, run n p events = some q ∧ q.gate = .drained ∧
      events.length = p.active + 1 := by
  by_cases idle : p.active = 0
  · exact ⟨[.drain true true], { p with gate := .drained },
      by simp [run, next, closed, idle, certify], rfl, by simp [idle]⟩
  have live := mt (zero_iff_quiet valid).mpr idle
  simp [Quiet] at live
  obtain ⟨i, hi, active⟩ := live
  let c := Command.worker i .reaped
  let q := update p i .reaped .retired
  have first : next n p c = some q := by
    cases slot : p.slots i <;> simp [slot, busy, c, q, next, hi, closed, step] at active ⊢
  have less : q.active < p.active := by
    change p.active - 1 < p.active
    omega
  obtain ⟨tail, last, done, drained, length⟩ :=
    drain_path (preserves valid first) (by simp [q, update, closed])
  refine ⟨c :: tail, last, by simp [run, first, done], drained, ?_⟩
  change tail.length = p.active - 1 + 1 at length
  simp [length]
  omega
termination_by p.active

-- Every accepted global history induces a local Trace. Sealing, drain
-- and peer events are invisible to the handle.
def project (i : Nat) : List Command → List Event
  | [] => []
  | .worker w e :: cs => if i = w then e :: project i cs else project i cs
  | _ :: cs => project i cs

theorem projection (accepted : run n p cs = some q) (i : Nat) :
    Trace (p.slots i) (project i cs) (q.slots i) := by
  induction cs generalizing p with
  | nil =>
    simp [run] at accepted
    subst q
    exact .nil _
  | cons c cs ih =>
    obtain ⟨r, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    have tail := ih rest
    cases c with
    | worker w e =>
      simp [next] at first
      obtain ⟨_, d, localStep, rfl⟩ := first
      by_cases h : i = w
      · subst i
        simp [update] at tail
        simpa [project] using Trace.cons localStep tail
      · simpa [project, h, update] using tail
    | stop | drain =>
      simp [next] at first
      obtain ⟨_, rfl⟩ := first
      exact tail

theorem per_worker_bounds (accepted : run n {} cs = some p) (i : Nat) :
    (project i cs).count .destroy ≤ (project i cs).count .create ∧
    (project i cs).count .create ≤ 1 :=
  bounds (projection accepted i)

-- Every allocated handle missing its destroy is eligible after drain,
-- including failed creates and interrupted resets. No other handle is.
theorem destroy_iff_owed (accepted : run n {} cs = some p) (drained : p.gate = .drained)
    (hw : w < n) :
    (next n p (.worker w .destroy)).isSome ↔
      (project w cs).count .destroy < (project w cs).count .create := by
  have valid := reachable accepted
  have idle := (zero_iff_quiet valid).mp (valid.2 drained) w hw
  have balance := accounting (projection accepted w)
  change allocated .unused + _ = _ ∧ destroyed .unused + _ = _ at balance
  cases slot : p.slots w <;>
    simp [slot, busy, allocated, destroyed, next, hw, drained, step] at idle balance ⊢ <;>
    omega

end HoiminOracle.ManagedEnvironment.Pool
