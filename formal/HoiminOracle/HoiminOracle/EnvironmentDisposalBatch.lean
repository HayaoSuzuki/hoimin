import HoiminOracle.EnvironmentDisposalModel

namespace HoiminOracle.EnvironmentDisposal.Batch

-- One shutdown_owner lock acquisition permits one call to submit_pending.
-- A child may outlive that lock and publish before or after the next acquire.
inductive Owner where
  | absent | ready | spent
  deriving DecidableEq, Repr

structure Registry (n : Nat) where
  owner : Owner := .absent
  sealed : Bool := false
  reaped : Bool := false
  drained : Bool := false
  slots : Fin n → State := fun _ => .owed

inductive Command (n : Nat) where
  | acquire | reap | drain | leave | observe | submit (funded : Bool)
  | poll | ownerTimeout
  | cutoff (id : Fin n) | reject (id : Fin n) | launch (id : Fin n)
  | finish (id : Fin n) (result : Outcome) | loseReceipt (id : Fin n)
  deriving DecidableEq, Repr

variable {n : Nat}

def busy (s : Registry n) : Bool :=
  (List.finRange n).any fun i => s.slots i == .registered || s.slots i == .running

def pending (s : Registry n) : Bool :=
  (List.finRange n).any fun i => s.slots i == .owed

def quiet (s : Registry n) : Bool := s.sealed && s.reaped && s.drained

def enabled (s : Registry n) : Command n → Bool
  | .acquire => s.owner == .absent
  | .reap => s.sealed && !s.reaped
  | .drain => s.sealed && !s.drained
  | .leave | .poll => s.owner != .absent
  | .ownerTimeout => s.owner != .absent && busy s
  | .observe => s.owner != .absent && !busy s
  | .submit funded => s.owner == .ready && quiet s && funded && !busy s && pending s
  | .cutoff i | .reject i | .launch i => s.slots i == .registered
  | .finish i _ | .loseReceipt i => s.slots i == .running

-- An admission is broadcast to the whole registry under the lock. The
-- local step consumes only owed commands. Other publications target one ID.
def project (i : Fin n) : Command n → Input
  | .submit funded => .admit true funded
  | .cutoff w => if i = w then .expiredBeforeSpawn else .observe
  | .reject w => if i = w then .rejectBeforeSpawn else .observe
  | .launch w => if i = w then .spawn else .observe
  | .finish w o => if i = w then .finish o else .observe
  | .loseReceipt w => if i = w then .loseReceipt else .observe
  | .leave => .dropWaiter
  | _ => .observe

private def ownerAfter (owner : Owner) : Command n → Owner
  | .acquire => .ready
  | .leave | .observe | .ownerTimeout => .absent
  | .submit _ => .spent
  | _ => owner

private def advance (s : Registry n) (c : Command n) : Registry n :=
  { owner := ownerAfter s.owner c
    sealed := s.sealed || c == .acquire
    reaped := s.reaped || c == .reap
    drained := s.drained || c == .drain
    slots := fun i => step (s.slots i) (project i c) }

def next (s : Registry n) (c : Command n) : Option (Registry n) :=
  if enabled s c then some (advance s c) else none

def execute (s : Registry n) : List (Command n) → Option (Registry n)
  | [] => some s
  | c :: cs => (next s c).bind fun t => execute t cs

-- Pool.errors copies each issue under the registry lock. A caller that
-- times out waiting for shutdown_owner can read while the owner is busy.
def snapshot (s : Registry n) (i : Fin n) : Option Issue := observe (s.slots i)

variable {s t : Registry n} {cs : List (Command n)}

-- Count the unspent grant even across arbitrary child publications.
private def credit : Owner → Nat
  | .ready => 1
  | _ => 0

private theorem budget_step (c : Command n) (allowed : enabled s c) :
    credit (ownerAfter s.owner c) + (if c == .submit true then 1 else 0) ≤
      credit s.owner + (if c == .acquire then 1 else 0) := by
  cases c <;> simp [ownerAfter, credit, enabled] at allowed ⊢
  all_goals cases h : s.owner <;> simp_all

theorem budget (accepted : execute s cs = some t) :
    credit t.owner + cs.count (.submit true) ≤ credit s.owner + cs.count .acquire := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    simp
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    obtain ⟨allowed, rfl⟩ := (by simpa [next] using first :
      enabled s c = true ∧ advance s c = u)
    have one := budget_step c allowed
    have tail := ih rest
    simp only [List.count_cons, advance] at tail ⊢
    omega

theorem one_batch_per_owner (accepted : execute ({} : Registry n) cs = some t) :
    cs.count (.submit true) ≤ cs.count .acquire := by
  have b := budget accepted
  simp [credit] at b
  omega

theorem needs_new_owner (spent : s.owner = .spent) (accepted : execute s cs = some t)
    (same : Command.acquire ∉ cs) : Command.submit true ∉ cs := by
  have b := budget accepted
  rw [spent, List.count_eq_zero.mpr same] at b
  apply List.count_eq_zero.mp
  simp [credit] at b
  omega

theorem projection (accepted : execute s cs = some t) (i : Fin n) :
    t.slots i = run (s.slots i) (cs.map (project i)) := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    rfl
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    simp [next] at first
    obtain ⟨_, rfl⟩ := first
    exact ih rest

theorem terminal_persists (accepted : execute s cs = some t) (i : Fin n) (o : Outcome)
    (done : s.slots i = .terminal o) : t.slots i = .terminal o := by
  rw [projection accepted, done, stable]

theorem missing_persists (accepted : execute s cs = some t) (i : Fin n)
    (lost : s.slots i = .lost) : t.slots i = .lost := by
  rw [projection accepted, lost, lost_stable]

-- The global guard excludes every live registration, including a child
-- left behind by an earlier owner.
theorem submit_iff (funded : Bool) :
    (next s (.submit funded)).isSome ↔ s.owner = .ready ∧ quiet s ∧ funded ∧
      busy s = false ∧ pending s := by
  simp [next, enabled, and_assoc]

theorem submit_effect (can : enabled s (.submit true)) :
    next s (.submit true) = some { s with
      owner := .spent
      slots := fun i => step (s.slots i) (.admit true true) } := by
  simp [next, can, advance, project, ownerAfter,
    show (@Command.submit n true == .acquire) = false from rfl,
    show (@Command.submit n true == .reap) = false from rfl,
    show (@Command.submit n true == .drain) = false from rfl]

theorem launch_effect (i : Fin n) :
    next s (.launch i) = if s.slots i = .registered then
      some { s with slots := fun j => if j = i then .running else s.slots j }
    else none := by
  split <;> rename_i held <;> simp [next, enabled, advance, project, ownerAfter, held,
    show (Command.launch i == .acquire) = false from rfl,
    show (Command.launch i == .reap) = false from rfl,
    show (Command.launch i == .drain) = false from rfl]
  funext j
  by_cases same : j = i
  · subst j
    simp [held, step]
  · simp [same, step]

theorem registers_iff_owed (accepted : next s (.submit true) = some t) (i : Fin n) :
    t.slots i = .registered ↔ s.slots i = .owed := by
  have guard := (submit_iff (s := s) true).mp (by simp [accepted])
  have idle := guard.2.2.2.1
  simp [busy, List.mem_finRange] at idle
  have peer := idle i
  simp [next] at accepted
  obtain ⟨_, rfl⟩ := accepted
  cases h : s.slots i <;> simp_all [advance, project, step]

theorem return_iff_cutoff {c : Command n} (accepted : next s c = some t) (i : Fin n)
    (held : s.slots i ≠ .owed) : t.slots i = .owed ↔ c = .cutoff i := by
  simp [next] at accepted
  obtain ⟨allowed, rfl⟩ := accepted
  cases c <;> simp [enabled] at allowed <;>
    simp [advance, project, step, held] <;> grind [step]

-- Count actual launch commands. A disabled launch cannot silently become
-- an ignored local input and disappear from this bound.
theorem starts (accepted : execute s cs = some t) (i : Fin n) :
    started (s.slots i) + cs.count (.launch i) = started (t.slots i) := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    simp
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    simp [next] at first
    obtain ⟨allowed, rfl⟩ := first
    have one : started (s.slots i) + (if c == .launch i then 1 else 0) =
        started ((advance s c).slots i) := by
      cases c <;> simp [enabled] at allowed <;>
        simp [advance, project, step, started] <;> grind [step, started]
    have tail := ih rest
    rw [List.count_cons]
    omega

theorem launches_match (accepted : execute s cs = some t) (i : Fin n) :
    cs.count (.launch i) = launches (s.slots i) (cs.map (project i)) := by
  have h := starts accepted i
  rw [projection accepted] at h
  exact Nat.add_left_cancel (h.trans (accounting _ _).symm)

theorem at_most_one_launch (accepted : execute ({} : Registry n) cs = some t) (i : Fin n) :
    cs.count (.launch i) ≤ 1 := by
  rw [launches_match accepted]
  exact at_most_once _

-- Count actual per-ID admissions, including grants that expired before
-- spawn. The ITF replay reconstructs this total from cutoffs and the slot.
def registrations (i : Fin n) (s : Registry n) : List (Command n) → Nat
  | [] => 0
  | c :: rest =>
    (if c = .submit true ∧ s.slots i = .owed then 1 else 0) +
      registrations i (advance s c) rest

def held : State → Nat
  | .owed => 0
  | _ => 1

private theorem registration_step {c : Command n} (i : Fin n) (accepted : next s c = some t) :
    held (s.slots i) + (if c = .submit true ∧ s.slots i = .owed then 1 else 0) =
      (if c == .cutoff i then 1 else 0) + held (t.slots i) := by
  by_cases owed : s.slots i = .owed
  · simp [next] at accepted
    obtain ⟨allowed, rfl⟩ := accepted
    cases c <;> simp [enabled] at allowed <;>
      simp [advance, project, owed, held, step] <;> grind [step, held]
  · have back := return_iff_cutoff accepted i owed
    have prior : held (s.slots i) = 1 := by cases h : s.slots i <;> simp_all [held]
    rw [prior]
    cases h : t.slots i <;> simp_all [held]

theorem registration_balance (accepted : execute s cs = some t) (i : Fin n) :
    held (s.slots i) + registrations i s cs = cs.count (.cutoff i) + held (t.slots i) := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    simp [registrations]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    have one := registration_step i first
    have tail := ih rest
    simp [next] at first
    obtain ⟨_, rfl⟩ := first
    rw [registrations, List.count_cons]
    omega

-- Distinguish a rejection from both a returned command and a lost
-- post-launch receipt using the actual commands of the shared history.
theorem rejection_iff (accepted : execute s cs = some t) (i : Fin n) :
    t.slots i = .rejected ↔ s.slots i = .rejected ∨ .reject i ∈ cs := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    simp
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    simp [next] at first
    obtain ⟨allowed, rfl⟩ := first
    rw [ih rest, List.mem_cons]
    cases c <;> simp [enabled] at allowed <;>
      simp [advance, project, step] <;> grind [step]

theorem rejection_accounting (accepted : execute ({} : Registry n) cs = some t) (i : Fin n)
    (rejected : .reject i ∈ cs) :
    observe (t.slots i) = some .preSpawnFailure ∧ cs.count (.launch i) = 0 ∧
      registrations i {} cs = cs.count (.cutoff i) + 1 := by
  have final := (rejection_iff accepted i).mpr (.inr rejected)
  have count := starts accepted i
  have balance := registration_balance accepted i
  simp [final, started, held, observe] at count balance ⊢
  exact ⟨count, balance⟩

-- Even if other IDs keep cycling through cutoff and resubmission, a
-- rejected ID cannot be registered again.
theorem rejected_suffix (accepted : execute s cs = some t) (i : Fin n)
    (rejected : s.slots i = .rejected) :
    t.slots i = .rejected ∧ registrations i s cs = 0 := by
  constructor
  · rw [projection accepted, rejected, rejected_stable]
  · induction cs generalizing s with
    | nil => rfl
    | cons c cs ih =>
      obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
      simp [next] at first
      obtain ⟨_, rfl⟩ := first
      have same : (advance s c).slots i = .rejected := by simp [advance, rejected, step]
      simp [registrations, rejected, ih rest same]

-- In a settled pool, count cutoffs as well as launches. Zero launches
-- alone cannot distinguish a retryable command from a spent one.
theorem settled_rejection_iff (accepted : execute ({} : Registry n) cs = some t)
    (idle : busy t = false) (i : Fin n) :
    .reject i ∈ cs ↔ cs.count (.launch i) = 0 ∧
      registrations i {} cs = cs.count (.cutoff i) + 1 := by
  have evidence := rejection_iff accepted i
  have count := starts accepted i
  have balance := registration_balance accepted i
  simp [busy, List.mem_finRange] at idle
  have settled := idle i
  cases h : t.slots i <;> simp [h, started, held] at evidence count balance settled <;>
    simp [evidence, count, balance]

theorem awaiting_iff (s : Registry n) (i : Fin n) :
    snapshot s i = some .awaitingReceipt ↔ s.slots i = .registered ∨ s.slots i = .running := by
  cases h : s.slots i <;> simp [snapshot, h, observe]
  rename_i o
  rcases o with ⟨t, c⟩
  cases c <;> cases t <;> simp

theorem busy_iff_awaiting (s : Registry n) :
    busy s ↔ ∃ i, snapshot s i = some .awaitingReceipt := by
  simp [busy, List.mem_finRange, awaiting_iff]

private theorem observe_slots (f : Fin n → State) : (fun i => step (f i) .observe) = f := by
  funext i
  cases f i <;> rfl

private theorem poll_identity (s : Registry n) : advance s .poll = s := by
  simp [advance, ownerAfter, project, observe_slots,
    show (@Command.poll n == .acquire) = false from rfl,
    show (@Command.poll n == .reap) = false from rfl,
    show (@Command.poll n == .drain) = false from rfl]

theorem poll_iff : next s .poll = some t ↔ s.owner ≠ .absent ∧ s = t := by
  simp [next, enabled, poll_identity]

-- Erasing every contended read preserves acceptance and the entire final
-- registry, including the owner's remaining grant and all per-ID states.
theorem erase_polls (accepted : execute s cs = some t) :
    execute s (cs.filter (· != .poll)) = some t := by
  induction cs generalizing s with
  | nil => exact accepted
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    by_cases h : c = .poll
    · subst c
      obtain ⟨_, rfl⟩ := poll_iff.mp first
      simpa using ih rest
    · simp [h, execute, first, ih rest]

-- A definite result (including clean removal or lost evidence) visible
-- to a competing observer stays visible in every later snapshot.
theorem published_persists (accepted : execute s cs = some t) (i : Fin n)
    (submitted : snapshot s i ≠ some .deferred)
    (published : snapshot s i ≠ some .awaitingReceipt) :
    snapshot t i = snapshot s i := by
  unfold snapshot at *
  rw [projection accepted]
  cases h : s.slots i <;>
    simp [h, observe, rejected_stable, lost_stable, stable] at submitted published ⊢

-- The waiting deadline expires while a command still awaits publication.
-- This returns a snapshot and releases the lock, without a child cutoff.
theorem owner_timeout_iff : next s .ownerTimeout = some t ↔
    s.owner ≠ .absent ∧ busy s ∧ { s with owner := .absent } = t := by
  simp [next, enabled, advance, project, ownerAfter, observe_slots, and_assoc,
    show (@Command.ownerTimeout n == .acquire) = false from rfl,
    show (@Command.ownerTimeout n == .reap) = false from rfl,
    show (@Command.ownerTimeout n == .drain) = false from rfl]

theorem timeout_handoff (sealed : s.sealed) (expired : next s .ownerTimeout = some t) :
    snapshot t = snapshot s ∧ (next t .acquire).isSome ∧
    execute t [.acquire, .submit true] = none ∧
    execute t [.acquire, .ownerTimeout] = some t := by
  obtain ⟨_, active, rfl⟩ := owner_timeout_iff.mp expired
  let ready := { s with owner := Owner.ready }
  have acquire : next { s with owner := .absent } .acquire = some ready := by
    simp [next, enabled, advance, ownerAfter, project, observe_slots, ready, sealed,
      show (@Command.acquire n == .reap) = false from rfl,
      show (@Command.acquire n == .drain) = false from rfl]
  have held : busy ready := active
  have blocked : next ready (.submit true) = none := by simp [next, enabled, held]
  have again : next ready .ownerTimeout = some { s with owner := .absent } :=
    owner_timeout_iff.mpr ⟨by simp [ready], held, rfl⟩
  exact ⟨rfl, by simp [acquire], by simp [execute, acquire, blocked], by simp [execute, acquire, again]⟩

-- Only a child publication can settle an outstanding registration.
-- Launch itself still leaves an awaiting receipt.
def publishes (i : Fin n) : Command n → Prop
  | .cutoff j | .reject j | .finish j _ | .loseReceipt j => i = j
  | _ => False

private theorem awaiting_or_published (accepted : execute s cs = some t) (i : Fin n)
    (waiting : snapshot s i = some .awaitingReceipt) :
    snapshot t i = some .awaitingReceipt ∨ ∃ c ∈ cs, publishes i c := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at accepted
    subst t
    exact .inl waiting
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp accepted
    by_cases done : publishes i c
    · exact .inr ⟨c, List.mem_cons_self, done⟩
    have still : snapshot u i = some .awaitingReceipt := by
      simp [next] at first
      obtain ⟨_, rfl⟩ := first
      rw [awaiting_iff] at waiting ⊢
      rcases waiting with h | h <;> cases c <;> simp [publishes] at done <;>
        simp [advance, project, h, done, step] <;> grind [step]
    rcases ih rest still with waiting | ⟨event, mem, pub⟩
    · exact .inl waiting
    · exact .inr ⟨event, List.mem_cons_of_mem _ mem, pub⟩

theorem publication_before_submit {u : Registry n} (accepted : execute s cs = some t)
    (submit : next t (.submit true) = some u) (i : Fin n)
    (waiting : snapshot s i = some .awaitingReceipt) :
    ∃ c ∈ cs, publishes i c := by
  rcases awaiting_or_published accepted i waiting with still | settled
  · have idle := ((submit_iff (s := t) true).mp (by simp [submit])).2.2.2.1
    have active := (busy_iff_awaiting t).mpr ⟨i, still⟩
    simp [idle] at active
  · exact settled

private theorem no_registrations (s : Registry n) (i : Fin n)
    (none : Command.submit true ∉ cs) : registrations i s cs = 0 := by
  induction cs generalizing s with
  | nil => rfl
  | cons c cs ih =>
    simp at none
    simp [registrations, Ne.symm none.1, ih _ none.2]

-- A fresh grant cannot reuse any consumed command unless a pre-spawn
-- cutoff returned that particular command since the previous snapshot.
theorem first_retry_iff {u : Registry n}
    (accepted : execute s cs = some t) (first : Command.submit true ∉ cs)
    (submit : next t (.submit true) = some u) (i : Fin n) (consumed : s.slots i ≠ .owed) :
    u.slots i = .registered ↔ .cutoff i ∈ cs := by
  have balance := registration_balance accepted i
  rw [no_registrations _ _ first] at balance
  have prior : held (s.slots i) = 1 := by
    cases h : s.slots i <;> first | rfl | exact (consumed h).elim
  rw [prior] at balance
  rw [registers_iff_owed submit, ← List.count_pos_iff]
  cases h : t.slots i <;> simp only [h, held] at balance <;>
    simp only [reduceCtorEq, false_iff, true_iff] <;> omega

-- At the first new batch, an ID still awaiting a receipt at the timeout
-- is re-registered exactly when its own pre-spawn cutoff intervened.
theorem handoff_retry_iff {u v : Registry n} (expired : next s .ownerTimeout = some t)
    (accepted : execute t cs = some u) (first : Command.submit true ∉ cs)
    (submit : next u (.submit true) = some v) (i : Fin n)
    (waiting : snapshot s i = some .awaitingReceipt) :
    v.slots i = .registered ↔ .cutoff i ∈ cs := by
  obtain ⟨_, _, rfl⟩ := owner_timeout_iff.mp expired
  apply first_retry_iff accepted first submit
  rcases (awaiting_iff s i).mp waiting with h | h <;> simp [h]

theorem quiet_next {c : Command n} (h : next s c = some t) (proof : quiet s) :
    quiet t := by
  simp [next] at h
  obtain ⟨_, rfl⟩ := h
  simp [quiet] at proof
  simp [quiet, advance, proof.1.1, proof.1.2, proof.2]

-- In the absence of contention a caller can renew a spent grant
-- without changing the registry or the evidence it has already seen.
def renewal : Owner → List (Command n)
  | .ready => []
  | .absent => [.acquire]
  | .spent => [.leave, .acquire]

theorem renew (proof : quiet s) :
    execute s (renewal s.owner) = some { s with owner := .ready } := by
  have same : (fun i => step (s.slots i) .dropWaiter) = s.slots := by
    funext i
    cases s.slots i <;> rfl
  simp [quiet] at proof
  cases owner : s.owner <;>
    simp [renewal, execute, next, enabled, owner, advance, ownerAfter, project, same,
      observe_slots, proof.1.1, proof.1.2, proof.2]
  all_goals cases s <;> simp_all

end HoiminOracle.EnvironmentDisposal.Batch
