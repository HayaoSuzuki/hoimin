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
  | poll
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
  | .leave | .observe => .absent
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

private theorem poll_identity (s : Registry n) : advance s .poll = s := by
  have slots : (fun i => step (s.slots i) .observe) = s.slots := by
    funext i
    cases s.slots i <;> rfl
  simp [advance, ownerAfter, project, slots,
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

end HoiminOracle.EnvironmentDisposal.Batch
