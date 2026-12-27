import HoiminOracle.CandidateDispatchProofs

namespace HoiminOracle.CandidateDispatch.Drain

-- The unloaded suffix of the stopped queue. Earlier pending applies
-- already own their bodies and precede this suffix in request order.
def handoff (p : Plan) (s : State) : List Nat :=
  match s.phase with
  | .scanning => p.priority.filter (fun id => decide (id ∈ s.found))
  | .fetching id rest => id :: rest
  | _ => []

theorem known_only {p : Plan} {s : State} {records applied : List Nat}
    (ordered : p.mode = .ordered) (path : Path p s records applied) :
    applied ++ handoff p s = p.priority.filter (fun id => decide (id ∈ records)) := by
  have selected : ∀ id ∈ p.priority, id ∈ p.requested :=
    fun id h => (priority_mem p id).mp h
  have complete (full : p.missing s.found = none) :
      p.priority.filter (fun id => decide (id ∈ records)) = p.priority := by
    have ready := (all_found _ _).mp full
    rw [path.found] at ready
    apply List.filter_eq_self.mpr
    intro n member
    exact decide_eq_true ((discovered_mem p records n).mp (ready n (selected n member))).1
  have h := path.valid
  cases phase : s.phase with
  | scanning =>
    simp [Valid, phase, ordered] at h
    simp only [handoff, phase, path.found, h, List.nil_append]
    apply List.filter_congr
    intro id member
    simp [discovered_mem, selected id member]
  | applying id => simp [Valid, phase, ordered] at h
  | fetching id rest =>
    simp [Valid, phase, ordered] at h
    simp only [handoff, phase, h.2, complete h.1]
  | finished =>
    simp [Valid, phase, ordered] at h
    simp [handoff, phase, h.2, complete h.1]

def owned (p : Plan) (s : State) : List Nat :=
  match s.phase with
  | .scanning => []
  | _ => p.priority.take (p.priority.length - (handoff p s).length)

theorem owned_exact {p : Plan} {s : State} {records applied : List Nat}
    (ordered : p.mode = .ordered) (path : Path p s records applied) :
    owned p s = applied := by
  have h := path.valid
  have partition : s.phase ≠ .scanning → applied ++ handoff p s = p.priority := by
    intro past
    cases phase : s.phase <;> simp [Valid, phase, ordered] at h
    · contradiction
    · simpa [handoff, phase] using h.2
    · simp [handoff, phase, h.2]
  by_cases scanning : s.phase = .scanning
  · simp [Valid, scanning, ordered] at h
    simp [owned, scanning, h]
  · unfold owned
    split
    · contradiction
    · rw [← partition scanning, List.length_append, Nat.add_sub_cancel, List.take_left]

inductive Queue
  | ready (remaining : List Nat)
  | starting (id : Nat) (remaining : List Nat)
  | finishing (id : Nat) (remaining : List Nat)
  deriving DecidableEq, Repr

def Queue.pending : Queue → List Nat
  | .ready rest => rest
  | .starting id rest | .finishing id rest => id :: rest

inductive Input | stop | failRead | load | ack
  deriving DecidableEq, Repr

structure Move where
  queue : Queue
  reported : List Nat := []
  skipped : List Nat := []
  deriving DecidableEq, Repr

-- A repeated stop retires the read and reissues it for the same ID.
-- The report becomes visible only after the finish acknowledgement.
def advance : Queue → Input → Option Move
  | .ready (id :: rest), .stop => some { queue := .ready (id :: rest) }
  | .ready (id :: rest), .failRead => some { queue := .ready rest, skipped := [id] }
  | .ready (id :: rest), .load => some { queue := .starting id rest }
  | .starting id rest, .ack => some { queue := .finishing id rest }
  | .finishing id rest, .ack => some { queue := .ready rest, reported := [id] }
  | _, _ => none

inductive History (initial : List Nat) : Queue → List Nat → List Nat → Prop
  | start : History initial (.ready initial) [] []
  | next {q sent failed e m} :
    History initial q sent failed → advance q e = some m →
    History initial m.queue (sent ++ m.reported) (failed ++ m.skipped)

def work : Queue → Nat
  | .ready rest => 3 * rest.length
  | .starting _ rest => 3 * rest.length + 2
  | .finishing _ rest => 3 * rest.length + 1

theorem progress {q : Queue} {e : Input} {m : Move} (ran : advance q e = some m) :
    if e = .stop then m.queue = q else work m.queue < work q := by
  unfold advance at ran
  split at ran <;> cases ran <;> simp [work] <;> omega

variable {initial sent failed : List Nat} {q : Queue}

private theorem skip_one {id : Nat} {rest : List Nat} (unique : initial.Nodup)
    (eq : sent ++ id :: rest = initial.filter (fun n => decide (n ∉ failed))) :
    sent ++ rest = initial.filter (fun n => decide (n ∉ failed ++ [id])) := by
  have once : (sent ++ id :: rest).Nodup := by
    rw [eq]
    exact unique.filter _
  obtain ⟨_, tail, disjoint⟩ := List.nodup_append.mp once
  have prior : sent.filter (fun n => decide (n ≠ id)) = sent := by
    apply List.filter_eq_self.mpr
    exact fun n old => decide_eq_true (disjoint n old id (by simp))
  have later : rest.filter (fun n => decide (n ≠ id)) = rest := by
    apply List.filter_eq_self.mpr
    intro n member
    exact decide_eq_true (fun same => (List.nodup_cons.mp tail).1 (same ▸ member))
  have removed := congrArg (List.filter (fun n => decide (n ≠ id))) eq
  rw [List.filter_append, prior, List.filter_cons, ite_eq_right (by simp), later,
    List.filter_filter] at removed
  simpa [and_comm] using removed

theorem History.order (path : History initial q sent failed) (unique : initial.Nodup) :
    sent ++ q.pending = initial.filter (fun id => decide (id ∉ failed)) := by
  induction path with
  | start =>
    simp [Queue.pending]
    exact (List.filter_eq_self.mpr (by simp)).symm
  | next _ ran ih =>
    unfold advance at ran
    split at ran
    · cases ran
      simpa using ih
    · cases ran
      simpa [Queue.pending] using skip_one unique ih
    all_goals cases ran <;> simpa [Queue.pending] using ih

theorem History.failed_once (path : History initial q sent failed) (unique : initial.Nodup) :
    failed.Nodup ∧ ∀ id ∈ failed, id ∈ initial := by
  induction path with
  | start => simp
  | @next _ _ old _ _ prior ran ih =>
    unfold advance at ran
    split at ran
    · cases ran
      simpa using ih
    · rename_i id rest
      cases ran
      have pending := prior.order unique
      have member : id ∈ initial.filter (fun n => decide (n ∉ old)) := by
        rw [← pending]
        simp [Queue.pending]
      simp [List.mem_filter] at member
      simp [List.nodup_append, ih.1]
      grind
    all_goals cases ran <;> simpa using ih

-- All dispatched bodies are still held by the workers at interruption.
-- After reporting this prefix, only the unloaded suffix can fail a read.
theorem exact_reports {p : Plan} {s : State} {records applied : List Nat}
    (ordered : p.mode = .ordered) (source : Path p s records applied)
    (path : History (handoff p s) q sent failed) :
    applied ++ (sent ++ q.pending) =
      p.priority.filter (fun id => decide (id ∈ records ∧ id ∉ failed)) ∧
    (applied ++ (sent ++ q.pending)).Nodup := by
  have combined := known_only ordered source
  have unique : (applied ++ handoff p s).Nodup := by
    rw [combined]
    exact (priority_nodup p).filter _
  obtain ⟨_, tail, disjoint⟩ := List.nodup_append.mp unique
  have prior : applied.filter (fun id => decide (id ∉ failed)) = applied := by
    apply List.filter_eq_self.mpr
    intro id held
    exact decide_eq_true (fun skipped =>
      disjoint id held id ((path.failed_once tail).2 id skipped) rfl)
  have order := congrArg (List.filter (fun id => decide (id ∉ failed))) combined
  rw [List.filter_append, prior, ← path.order tail] at order
  rw [order]
  exact ⟨by simp [List.filter_filter, and_comm], ((priority_nodup p).filter _).filter _⟩

private theorem finish_ready {rest : List Nat}
    (path : History initial (.ready rest) sent failed) :
    History initial (.ready []) (sent ++ rest) failed := by
  induction rest generalizing sent with
  | nil => simpa using path
  | cons id tail ih =>
    have loaded : advance (.ready (id :: tail)) .load =
        some { queue := .starting id tail } := rfl
    have started : advance (.starting id tail) .ack =
        some { queue := .finishing id tail } := rfl
    have finished : advance (.finishing id tail) .ack =
        some { queue := .ready tail, reported := [id] } := rfl
    have next := ((path.next loaded).next started).next finished
    simp only [List.append_nil] at next
    simpa using ih next

theorem can_report_all (ids : List Nat) : History ids (.ready []) ids [] := by
  simpa using finish_ready (History.start (initial := ids))

end HoiminOracle.CandidateDispatch.Drain
