import HoiminOracle.EnvironmentOrphan

namespace HoiminOracle.EnvironmentDisposal.Orphan

open Batch EnvironmentHandoff

variable {n : Nat} {s t : Model n} {es : List (Event n)} {i : Fin n}

def complete (s : Model n) : Prop := ∀ i, s.gone i = false

-- Loss of a callback is a permanent awaiting receipt. A live callback
-- can still return success, so the best achievable report omits it.
def retained (s : Model n) (i : Fin n) :=
  if s.gone i then some Issue.awaitingReceipt else Retry.retained (issue s i)

theorem unavoidable (valid : Sound s) (path : play s es = some t)
    (fixed : retained s i ≠ none) : issue t i = retained s i := by
  cases gone : s.gone i with
  | true => simpa [retained, gone] using (after_loss valid path gone).2.1
  | false =>
    simp [retained, visible, gone] at fixed ⊢
    have observed := Retry.unavoidable (refines path) i fixed
    cases lost : t.gone i
    · exact observed
    · obtain ⟨b, mem⟩ := ((history path i).mp lost).resolve_left (by simp [gone])
      obtain ⟨left, right, eq⟩ := List.append_of_mem mem
      subst es
      have through : ∃ u v, play s left = some u ∧ advance u (.disappear i b) = some v := by
        clear observed mem valid fixed gone
        induction left generalizing s with
        | nil =>
          obtain ⟨v, head, _⟩ := Option.bind_eq_some_iff.mp path
          exact ⟨s, v, rfl, head⟩
        | cons e es ih =>
          obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp path
          obtain ⟨q, r, mid, last⟩ := ih rest
          exact ⟨q, r, by simp [play, head, mid], last⟩
      obtain ⟨u, v, prefixPath, head⟩ := through
      have block := Retry.unavoidable (refines prefixPath) i fixed
      have grant := projects (s := u) (t := v) (es := [.disappear i b]) (by simp [play, head])
      have never (o : Option Issue) : Retry.retained o ≠ some .awaitingReceipt := by
        cases o with
        | none => simp [Retry.retained]
        | some x => cases x <;> simp [Retry.retained]
      apply False.elim (never _ (block.symm.trans ?_))
      cases b <;> simp [log, Retry.commands, encode, execute, next, enabled] at grant <;>
        simp [snapshot, grant.1, observe]

theorem no_error (valid : Sound s) (i : Fin n) :
    issue s i = none ↔ snapshot s.retry.pool i = none := by
  rw [visible]
  cases gone : s.gone i
  · simp
  · rcases valid i gone with h | h <;> simp [snapshot, h, observe]

private theorem full (allThere : complete s) : raw s = s.retry.pool := by
  simp [raw, allThere _]

theorem settled :
    Settled (raw s) ↔ Settled s.retry.pool ∧ complete s := by
  constructor
  · intro h
    have allThere : complete s := by
      intro i
      cases gone : s.gone i
      · rfl
      · have reported : issue s i = some .awaitingReceipt := by simp [visible, gone]
        have busy := (busy_iff_awaiting (raw s)).mpr ⟨i, reported⟩
        simp [h.2] at busy
    exact ⟨full allThere ▸ h, allThere⟩
  · rintro ⟨h, allThere⟩
    rwa [full allThere]

private theorem lift {events : List (Retry.Event n)} {q : Retry.Model n}
    (path : Retry.run s.retry events = some q) :
    play s (events.map Event.normal) = some { s with retry := q } := by
  induction events generalizing s with
  | nil => obtain rfl := Option.some.inj path; rfl
  | cons e es ih =>
    obtain ⟨u, head, rest⟩ := Option.bind_eq_some_iff.mp path
    simpa [play, advance, encode, head] using ih (s := { s with retry := u }) rest

theorem best_case (proof : quiet s.retry.pool) (ok : Retry.CanFinish s.retry) :
    ∃ es t, play s es = some t ∧ Settled t.retry.pool ∧
      es.length ≤ 3 * Progress.remaining s.retry.pool ∧
      t.gone = s.gone ∧ ∀ i, issue t i = retained s i := by
  obtain ⟨es, q, run, done, bound, report⟩ := Retry.best_case proof ok
  refine ⟨_, _, lift (s := s) run, done, by simpa using bound, rfl, fun i => ?_⟩
  cases gone : s.gone i <;> simp [visible, retained, gone, report]

theorem no_work_iff (proof : quiet s.retry.pool) :
    (∃ es t, play s es = some t ∧ Settled t.retry.pool) ↔ Retry.CanFinish s.retry := by
  constructor
  · rintro ⟨_, _, path, done⟩
    exact Retry.necessary (refines path) done
  · intro ok
    obtain ⟨es, t, path, done, _⟩ := best_case proof ok
    exact ⟨es, t, path, done⟩

theorem no_wait_iff (proof : quiet s.retry.pool) :
    (∃ es t, play s es = some t ∧ Settled (raw t)) ↔ Retry.CanFinish s.retry ∧ complete s := by
  constructor
  · rintro ⟨es, t, path, done⟩
    obtain ⟨quiet, allThere⟩ := settled.mp done
    refine ⟨Retry.necessary (refines path) quiet, fun i => ?_⟩
    have stable := history path i
    simp [allThere i] at stable
    exact stable.1
  · rintro ⟨ok, allThere⟩
    obtain ⟨es, t, path, done, _, same, _⟩ := best_case proof ok
    exact ⟨es, t, path, settled.mpr ⟨done, by unfold complete; rw [same]; exact allThere⟩⟩

theorem clear_iff (valid : Sound s) (proof : quiet s.retry.pool) :
    (∃ es t, play s es = some t ∧ Settled t.retry.pool ∧ ∀ i, issue t i = none) ↔
      Retry.CanFinish s.retry ∧ ∀ i, retained s i = none := by
  constructor
  · rintro ⟨_, _, path, done, clean⟩
    refine ⟨Retry.necessary (refines path) done, fun i => ?_⟩
    by_cases fixed : retained s i = none
    · exact fixed
    · exact (unavoidable valid path fixed).symm.trans (clean i)
  · rintro ⟨ok, clean⟩
    obtain ⟨es, t, path, done, _, _, report⟩ := best_case proof ok
    exact ⟨es, t, path, done, fun i => (report i).trans (clean i)⟩

private theorem cutoff :
    Command.cutoff i ∈ log es ↔ Event.normal (.batch (.cutoff i)) ∈ es := by
  simp only [log, Retry.commands, List.mem_filterMap, List.mem_map]
  constructor
  · rintro ⟨_, ⟨x, mem, rfl⟩, eq⟩
    cases x with
    | normal e => cases e <;> simp [encode] at eq; subst_vars; exact mem
    | disappear _ started => cases started <;> simp [encode] at eq
  · intro mem
    exact ⟨_, ⟨.normal (.batch (.cutoff i)), mem, rfl⟩, rfl⟩

-- A physical receipt may still be missing at the next submission.
-- No intervening loss or generic rejection authorizes its retry.
theorem retry_iff {u : Model n} (valid : Sound s) (path : play s es = some t)
    (first : Command.submit true ∉ log es)
    (submit : advance t (.normal (.batch (.submit true))) = some u)
    (pending : issue s i = some .awaitingReceipt) :
    u.retry.pool.slots i = .registered ↔ Event.normal (.batch (.cutoff i)) ∈ es := by
  have prior : s.retry.pool.slots i ≠ .owed := by
    rw [ne_eq, ← deferred valid, pending]
    simp
  have one := projects (s := t) (t := u) (es := [.normal (.batch (.submit true))])
    (by simp [play, submit])
  have next : Batch.next t.retry.pool (.submit true) = some u.retry.pool := by
    simpa [log, Retry.commands, encode, execute] using one
  rw [first_retry_iff (projects path) first next i prior, cutoff]

-- Handoff counts an abstract destroy obligation, independently of
-- whether an OS child ever starts. A retained awaiting receipt is still
-- an unresolved handle even after the final activity guard disappears.
theorem handoff {prior : ManagedEnvironment.Slot}
    (old : prior = .retired ∨ prior = .dirty)
    (path : play { retry := { pool := start n } } es = some t)
    (done : Settled t.retry.pool) (i : Fin n) :
    ((log es).flatMap (events i)).count .destroy = 1 ∧
    registrations i (start n) (log es) = (log es).count (.cutoff i) + 1 ∧
    (view prior (t.retry.pool.slots i) = .done ↔ issue t i = none) ∧
    (view prior (t.retry.pool.slots i) = .leaked ↔ (issue t i).isSome) := by
  obtain ⟨one, count, removed, unresolved⟩ := settlement old (projects path) done i
  have valid := sound (by simp [Sound]) path
  refine ⟨one, count, removed.trans (no_error valid i).symm, unresolved.trans ?_⟩
  rw [Option.isSome_iff_ne_none, Option.isSome_iff_ne_none, ne_eq, ne_eq, no_error valid]

end HoiminOracle.EnvironmentDisposal.Orphan
