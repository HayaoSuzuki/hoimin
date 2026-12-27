import HoiminOracle.DispatchRegistrationProofs
import HoiminOracle.EnvironmentPoolSettlement

namespace HoiminOracle.ManagedEnvironment.Drain

open DispatchRegistration (Frame Ticket Gap)
open EnvironmentHandoff (ids start)
open EnvironmentDisposal

-- One observe_shutdown iteration under the shutdown owner's lock.
-- The two evidence frames matter only if all three counters read zero.
structure Reads where
  lifecycle : Frame
  processes : Frame
  outputs : Frame
  reap : Frame
  joined : Frame

def Ordered (r : Reads) : Prop :=
  Gap r.lifecycle r.processes ∧ Gap r.processes r.outputs ∧
  Gap r.outputs r.reap ∧ Gap r.reap r.joined

def observe (r : Reads) : DrainAccounting.Poll :=
  DrainAccounting.sample r.lifecycle.counts r.processes.counts r.outputs.counts
    r.reap.counts r.joined.counts

-- Each busy reservation is inside a distinct owned lifecycle. Additional
-- tickets can include work before reservation or a supervisor destructor.
def Held : Ticket → Prop
  | .owned _ .idle | .owned _ (.finished ..) => False
  | .owned .. => True
  | _ => False

def Tracked (n : Nat) (p : Pool.State) (f : Frame) : Prop :=
  ∃ owner : Fin f.tickets.length → Option Nat, ∀ w, w < n → Pool.busy (p.slots w) →
    ∃ i, owner i = some w ∧ Held (f.tickets.get i)

def Clear (f : Frame) : Prop :=
  ∀ t ∈ f.tickets, t.slot.cost.report = (true, true)

variable {r : Reads} {n : Nat} {p q : Pool.State} {f : Frame} {now deadline : Nat}
  {cs : List Pool.Command}

theorem evidence_iff (ordered : Ordered r) :
    (observe r).evidence = (true, true) ↔ Clear r.lifecycle := by
  obtain ⟨ab, bc, cd, de⟩ := ordered
  rw [observe, DispatchRegistration.shutdown_poll ab bc cd de]
  simp [Frame.counts, DrainAccounting.report_all, Clear, Prod.ext_iff, forall_and]

private theorem held_not_clear {t : Ticket} (held : Held t) :
    t.slot.cost.report ≠ (true, true) := by
  cases t with
  | owned waiting stage =>
    cases stage <;> simp [Held, Ticket.slot, DrainAccounting.Slot.cost,
      DrainAccounting.Counters.report, DrainAccounting.Counters.idle, Nat.add_eq_zero_iff] at *
  | _ => contradiction

theorem quiet (tracked : Tracked n p f) (clear : Clear f) : Pool.Quiet n p := by
  obtain ⟨_, covered⟩ := tracked
  intro w hw
  cases live : Pool.busy (p.slots w) with
  | false => rfl
  | true =>
    obtain ⟨i, _, held⟩ := covered w hw live
    exact False.elim (held_not_clear held (clear _ (List.get_mem _ i)))

-- Only model a funded certificate here. Even a settled poll with good
-- evidence can reach the deadline before authorize_cleanup checks it.
def authorize (n : Nat) (p : Pool.State) (r : Reads) (now deadline : Nat) : Option Pool.State :=
  if now < deadline then
    Pool.next n p (.drain (observe r).evidence.1 (observe r).evidence.2)
  else none

theorem authorize_valid_iff (valid : Pool.Valid n p) (closed : p.gate = .closed)
    (tracked : Tracked n p r.lifecycle) (ordered : Ordered r) :
    (authorize n p r now deadline).isSome ↔ now < deadline ∧ Clear r.lifecycle := by
  by_cases funded : now < deadline
  · rw [authorize, ite_eq_left funded, Pool.drain_valid_iff valid]
    have iff := evidence_iff ordered
    rw [Prod.ext_iff] at iff
    exact ⟨fun h => ⟨funded, iff.mp h.2.2⟩, fun h => ⟨closed, quiet tracked h.2, iff.mpr h.2⟩⟩
  · simp [authorize, funded]

theorem authorize_iff (path : Pool.run n {} cs = some p) (closed : p.gate = .closed)
    (tracked : Tracked n p r.lifecycle) (ordered : Ordered r) :
    (authorize n p r now deadline).isSome ↔ now < deadline ∧ Clear r.lifecycle :=
  authorize_valid_iff (Pool.reachable path) closed tracked ordered

-- A success captures the allocated worker IDs, even when the list is
-- empty. Only a nonempty table admits an actual batch submission.
theorem table (path : Pool.run n {} cs = some p) (ok : authorize n p r now deadline = some q) :
    ∀ w, w < n → (w ∈ ids n q ↔ p.slots w ≠ .unused) := by
  unfold authorize at ok
  split at ok <;> try contradiction
  have init := EnvironmentHandoff.Global.first_drain path ok
  simp [Pool.next] at ok
  obtain ⟨_, rfl⟩ := ok
  intro w hw
  constructor
  · intro mem
    obtain ⟨i, eq⟩ := List.mem_iff_get.mp mem
    have e := (EnvironmentHandoff.eligible i).2
    rw [eq] at e
    rcases e with e | e <;> exact fun unused => by simp [unused] at e
  · exact fun used => Classical.byContradiction fun missing => used (init.2 w hw missing)

def submits (n : Nat) (p : Pool.State) (r : Reads) (now deadline : Nat) : Bool :=
  match authorize n p r now deadline with
  | none => false
  | some q => (Batch.next (start (ids n q).length) (.submit true)).isSome

theorem submits_of_table
    (h : (authorize n p r now deadline).isSome ↔ now < deadline ∧ Clear r.lifecycle)
    (covers : ∀ {q}, authorize n p r now deadline = some q →
      ∀ w, w < n → (w ∈ ids n q ↔ p.slots w ≠ .unused)) :
    submits n p r now deadline ↔
      now < deadline ∧ Clear r.lifecycle ∧ ∃ w, w < n ∧ p.slots w ≠ .unused := by
  unfold submits
  cases ok : authorize n p r now deadline with
  | none => simp [ok] at h; simp; grind
  | some q =>
    have valid := h.mp (by simp [ok])
    rw [EnvironmentHandoff.funded_iff]
    simp only [valid.1, valid.2, true_and]
    constructor
    · intro ne
      obtain ⟨w, mem⟩ := List.exists_mem_of_ne_nil _ ne
      have hw := List.mem_range.mp (List.mem_filter.mp mem).1
      exact ⟨w, hw, (covers ok w hw).mp mem⟩
    · rintro ⟨w, hw, used⟩
      exact List.ne_nil_of_mem ((covers ok w hw).mpr used)

theorem submits_iff (path : Pool.run n {} cs = some p) (closed : p.gate = .closed)
    (tracked : Tracked n p r.lifecycle) (ordered : Ordered r) :
    submits n p r now deadline ↔
      now < deadline ∧ Clear r.lifecycle ∧ ∃ w, w < n ∧ p.slots w ≠ .unused :=
  submits_of_table (authorize_iff path closed tracked ordered) (fun ok => table path ok)

-- A later wait can eliminate live tasks. It cannot repair a recorded
-- failure. This also covers the gap after Completion.stale_reap.
theorem permanent {earlier : Frame} (gap : Gap earlier r.lifecycle)
    (bad : earlier.counts.reapFailed ∨ earlier.counts.joinFailed) (ordered : Ordered r) :
    authorize n p r now deadline = none := by
  obtain ⟨es, path, _⟩ := gap.progress
  have lost := DrainAccounting.lost_exact earlier.counts es
  unfold Frame.counts at lost
  rw [DrainAccounting.simulate path] at lost
  have later : r.lifecycle.counts.reapFailed ∨ r.lifecycle.counts.joinFailed :=
    bad.elim (fun h => Or.inl (lost.1.mpr (.inl h))) (fun h => Or.inr (lost.2.mpr (.inl h)))
  obtain ⟨ab, bc, cd, de⟩ := ordered
  rw [authorize, observe, DispatchRegistration.shutdown_poll ab bc cd de]
  rcases later with fail | fail <;>
    simp [Pool.next, certify, DrainAccounting.Counters.report, fail] <;> split <;> simp_all

def frame (tickets : List Ticket) : Frame := ⟨{}, tickets⟩

-- An unpolled request is released between the first and second loads.
def dropped : Reads :=
  let before := frame [.submitted]
  let after := frame [.discarded]
  ⟨before, after, after, after, after⟩

def repeatPoll (f : Frame) : Reads := ⟨f, f, f, f, f⟩

theorem drop_between_reads :
    Ordered dropped ∧ observe dropped = ⟨false, false, false⟩ ∧
      observe (repeatPoll dropped.joined) = ⟨true, true, true⟩ := by
  have same : Gap dropped.joined dropped.joined :=
    ⟨[], [], .nil _, ⟨rfl, .inr rfl⟩, rfl⟩
  have gap : Gap dropped.lifecycle dropped.processes :=
    ⟨[], [.finish], .worker (left := []) (right := []) (s := .submitted)
      (t := .discarded) (op := .drop) rfl (.nil _), ⟨rfl, .inr rfl⟩, rfl⟩
  exact ⟨⟨gap, same, same, same⟩, rfl, rfl⟩

end HoiminOracle.ManagedEnvironment.Drain
