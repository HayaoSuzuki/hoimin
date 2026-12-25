import HoiminOracle.ManagedSelection
import HoiminOracle.ManagedEnvironmentClaims

namespace HoiminOracle.ManagedEnvironment.Routing

open EnvironmentDisposal (Origin Hook)
open Contention (Command State)
open Contention.Interruption (Input Model execute encode)

-- The worker number in a process result and the optional destination
-- of a reservation have different meanings in an unconfigured handler.
inductive Context where
  | probe | hook (phase : Hook) | test (origin : Origin) (worker : Nat)
  deriving DecidableEq

def worker : Context → Option Nat
  | .test _ w => some w
  | .probe | .hook _ => none

def destination (configured : Bool) (x : Context) : Option Nat :=
  if configured then worker x else none

inductive Route where
  | direct | unavailable | create | reset
  deriving DecidableEq, Repr

def enter (configured : Bool) (x : Context) (sealed : Bool) (s : Slot) : Route :=
  match destination configured x with
  | none => .direct
  | some _ =>
    match Admission.reserve s sealed with
    | some .creating => .create
    | some .resetting => .reset
    | _ => .unavailable

theorem target (configured : Bool) (x : Context) (w : Nat) :
    destination configured x = some w ↔ configured ∧ ∃ origin, x = .test origin w := by
  cases configured <;> cases x <;> simp [destination, worker]

theorem direct (configured : Bool) (x : Context) (closed : Bool) (s : Slot) :
    enter configured x closed s = .direct ↔ configured = false ∨ worker x = none := by
  cases configured <;> cases x <;> simp [enter, destination, worker]
  split <;> simp

theorem no_recursion (configured sealed : Bool) (s : Slot) (h : Hook) :
    enter configured (.hook h) sealed s = .direct ∧
    enter configured .probe sealed s = .direct := by
  cases configured <;> exact ⟨rfl, rfl⟩

theorem managed (o : Origin) (w : Nat) (sealed : Bool) (s : Slot) :
    let r := enter true (.test o w) sealed s
    (r = .create ↔ sealed = false ∧ s = .unused) ∧
    (r = .reset ↔ sealed = false ∧ s = .dirty) ∧
    (r = .unavailable ↔ sealed ∨ (s ≠ .unused ∧ s ≠ .dirty)) := by
  cases s <;> cases sealed <;> simp [enter, destination, worker, Admission.reserve, step]

-- A queued worker that is routed to this registry either holds the
-- corresponding slot or returns a refusal without changing the slot.
theorem claim {j nextJob : Contention.Job} {s t : Slot} {o : Origin} {w : Nat}
    {closed : Bool} (moved : Contention.move closed j s .claim = some (nextJob, t)) :
    match enter true (.test o w) closed s with
    | .direct => False
    | .unavailable => nextJob.phase = .returning ∧ nextJob.reply = .unavailable ∧ t = s
    | .create => nextJob.phase = .holding ∧ t = .creating ∧ s = .unused
    | .reset => nextJob.phase = .holding ∧ t = .resetting ∧ s = .dirty := by
  simp [Contention.move] at moved
  obtain ⟨_, response⟩ := moved
  cases s <;> cases closed <;>
    simp [enter, destination, worker, Admission.reserve, step] at response ⊢ <;> grind

theorem same_route {k : Nat} {a : Fin k → Nat} {xs : List (Input k)} {m : Model k}
    (path : execute a {} xs = some m) (enabled : Bool) (x : Context) (w : Nat) :
    enter enabled x m.raw.sealed (m.raw.slots w) =
      enter enabled x m.raw.sealed ((Contention.Interruption.view m).slots w) := by
  unfold enter
  rw [Contention.Interruption.same_admission path w m.raw.sealed]

-- The contention projection contains only those submissions with a
-- destination. Other active calls still count as extra drain tickets.
variable {k n now deadline : Nat} {a : Fin k → Nat} {p q : State k} {c : Command k}
  {i : Fin k} {w : Nat} {cs : List (Command k)} {xs : List (Input k)} {m : Model k}
  {s : ManagedSelection.State} {ctx : Fin k → Context}

def configured (s : ManagedSelection.State) := decide (s.name ≠ .plain)

def Assigned (s : ManagedSelection.State) (ctx : Fin k → Context) (a : Fin k → Nat)
    (xs : List (Input k)) : Prop :=
  ∀ i, Command.act i .submit ∈ xs.flatMap encode →
    destination (configured s) (ctx i) = some (a i)

private theorem untouched (free : p.jobs i = {}) (path : Contention.run a p cs = some q)
    (skip : Command.act i .submit ∉ cs) : q.jobs i = {} := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; exact free
  | cons c cs ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp path
    simp only [List.mem_cons, not_or] at skip
    refine ih ?_ rest skip.2
    cases c with
    | close => simp [Contention.next] at head; obtain ⟨_, rfl⟩ := head; exact free
    | act j op =>
      obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp head
      by_cases same : i = j
      · subst j
        cases op <;> simp [Contention.move, free] at ok skip
      · simp [Contention.replace, same, free]

theorem claimant (path : execute a {} xs = some m) (assigned : Assigned s ctx a xs)
    (win : i ∈ Contention.claims a w {} (xs.flatMap encode)) :
    s.name ≠ .plain ∧ a i = w ∧ ∃ origin, ctx i = .test origin w := by
  have executed := (Contention.Interruption.from_empty path).1
  have seen := (Contention.attributed executed).mp win
  have submitted : Command.act i .submit ∈ xs.flatMap encode := by
    apply Classical.byContradiction
    intro missing
    have empty := untouched (i := i) rfl executed missing
    simp [Contention.Owns, Contention.Reports, empty] at seen
  have eq : a i = w := by
    rcases seen with h | h | h <;> exact h.1
  obtain ⟨selected, context⟩ := (target _ _ _).mp (assigned i submitted)
  exact ⟨of_decide_eq_true selected, eq, eq ▸ context⟩

-- The selector models one handle. Instantiate it once per worker. Its
-- reserve event is the first successful creation claim, never a reset.
def closeLog (issued : Bool) : List ManagedSelection.Command :=
  (if issued then [.reserve] else []) ++ [.close, .reap, .drain, .dispose]

private theorem noEvidence (h : ManagedSelection.Reachable s) :
    s.phase ≠ .closing → s.phase ≠ .closed → s.reaped = false ∧ s.output = false := by
  induction h with
  | initial => simp
  | @step u v c _ moved ih =>
    cases c <;> simp only [ManagedSelection.next] at moved <;>
      split at moved <;> try contradiction
    all_goals cases Option.some.inj moved <;> simp <;> grind

private theorem extend {history : List ManagedSelection.Command} {issued : Bool}
    (initial : ManagedSelection.run {} history = some s) (ready : s.phase = .admitted)
    (named : issued → s.name ≠ .plain) :
    ∃ final, ManagedSelection.run {} (history ++ closeLog issued) = some final ∧
      final.phase = .closed ∧ final.submitted = issued ∧
      (history ++ closeLog issued).count .reserve = issued.toNat := by
  have reachable := ManagedSelection.run_reachable .initial initial
  obtain ⟨reap, out⟩ := noEvidence reachable (by simp [ready]) (by simp [ready])
  have own := (ManagedSelection.accounting (by simp [ManagedSelection.Ownership]) initial).1
  simp [ManagedSelection.Ownership, ready] at own
  let final := { s with
    phase := ManagedSelection.Phase.closed, reserved := issued,
    reaped := true, output := true, submitted := issued }
  have suffix : ManagedSelection.run s (closeLog issued) = some final := by
    cases issued <;> simp at named <;>
      simp [closeLog, ManagedSelection.run, ManagedSelection.next, ready,
        reap, out, own.1, final, named]
  have append {u v z : ManagedSelection.State} {xs ys : List ManagedSelection.Command}
      (left : ManagedSelection.run u xs = some v) (right : ManagedSelection.run v ys = some z) :
      ManagedSelection.run u (xs ++ ys) = some z := by
    induction xs generalizing u with
    | nil => obtain rfl := Option.some.inj left; exact right
    | cons x xs ih =>
      obtain ⟨_, first, rest⟩ := Option.bind_eq_some_iff.mp left
      simp [ManagedSelection.run, first, ih rest]
  have join := append initial suffix
  exact ⟨final, join, rfl, rfl, (ManagedSelection.closed_count join rfl).1.symm⟩

-- Any actual claimant has passed all selection observations. Arbitrary
-- changes between observations, including edits after originals, are
-- not ruled out by this statement.
theorem evidence (ready : s.phase = .admitted) (reached : ManagedSelection.Reachable s)
    (path : execute a {} xs = some m) (assigned : Assigned s ctx a xs)
    (win : i ∈ Contention.claims a w {} (xs.flatMap encode)) :
    (∃ origin, ctx i = .test origin w) ∧
    (s.name = .database ∨ s.name = .queue) ∧ s.verified = {} ∧ s.projectAtReload = false ∧
      s.copied = {} ∧ s.live = {} ∧ s.publication = {} ∧ s.changed = {} := by
  obtain ⟨named, _, role⟩ := claimant path assigned win
  exact ⟨role, ManagedSelection.observed_clean reached (t := { s with
    phase := .active, reserved := true }) (by simp [ManagedSelection.next, ready, named])⟩

theorem handoff {history : List ManagedSelection.Command} {r : Drain.Reads} {pool : Pool.State}
    (initial : ManagedSelection.run {} history = some s) (ready : s.phase = .admitted)
    (path : execute a {} xs = some m) (assigned : Assigned s ctx a xs)
    (ok : Drain.authorize n (Contention.snapshot n (Contention.Interruption.view m))
      r now deadline = some pool) (hw : w < n) :
    let source := Contention.issuer a w (xs.flatMap encode)
    let log := history ++ closeLog source.isSome
    ∃ final, ManagedSelection.run {} log = some final ∧ final.phase = .closed ∧
      log.count .reserve = source.isSome.toNat ∧
      (final.submitted ↔ w ∈ EnvironmentHandoff.ids n pool) ∧
      (final.submitted ↔ ∃ j origin, source = some j ∧ ctx j = .test origin w) := by
  let source := Contention.issuer a w (xs.flatMap encode)
  have issued (j : Fin k) (h : source = some j) :=
    claimant (w := w) path assigned (List.mem_of_head? h)
  have named : source.isSome → s.name ≠ .plain := by
    intro yes
    obtain ⟨j, head⟩ := Option.isSome_iff_exists.mp yes
    exact (issued j head).1
  obtain ⟨final, run, closed, saved, count⟩ := extend initial ready named
  refine ⟨final, run, closed, count, ?_, ?_⟩
  · rw [saved, Contention.destroy_source path ok hw, Option.isSome_iff_exists]
    exact ⟨fun ⟨j, h⟩ => ⟨j, h, (issued j h).2.1⟩, fun ⟨j, h, _⟩ => ⟨j, h⟩⟩
  · rw [saved, Option.isSome_iff_exists]
    constructor
    · rintro ⟨j, h⟩
      obtain ⟨role, test⟩ := (issued j h).2.2
      exact ⟨j, role, h, test⟩
    · rintro ⟨j, _, h, _⟩
      exact ⟨j, h⟩

end HoiminOracle.ManagedEnvironment.Routing
