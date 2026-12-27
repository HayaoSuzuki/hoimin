import HoiminOracle.WorkerSettlementRecoveryProofs
import HoiminOracle.WorkerSettlementPeak

namespace HoiminOracle.WorkerSettlement.Recovery

def pending (session : Bool) (s : Stream.State) :=
  Team.remaining (s.team.workers.map (Team.Worker.withdraw session))

def limit (p : Stream.Plan) :=
  2 * min p.jobs p.total + (if p.session then 5 else 4)

theorem stream_bound {p : Stream.Plan} {s : Stream.State} {es : List Input} {t : Mode}
    (path : Stream.Reached p s) (active : s.team.mode = .active)
    (ok : run p.session (outputs false (pending p.session s)) es = some t) :
    es.length + rank p.session t ≤
      limit p + retries p.session (outputs false (pending p.session s)) es := by
  have capacity := Stream.failure_limit path active
  have h := bound ok
  rw [outputs_rank] at h
  simp only [limit, Failure.cost, Team.finalCost, ite_true, pending] at *
  omega

-- One extra diagnostic after a failed cleanup can use the last unit of
-- the bound, even when that diagnostic and the session close also fail.
private def tail (session : Bool) : List Input :=
  [.ack, .defer, .fail, .ack] ++ if session then [.fail] else []

private theorem finish (session reissued : Bool) (n : Nat) :
    let es := List.replicate n Input.ack ++ tail session
    run session (outputs reissued n) es = some .done ∧
      retries session (outputs reissued n) es = 0 := by
  induction n with
  | zero => cases session <;> cases reissued <;> exact ⟨rfl, rfl⟩
  | succ n ih =>
    simp only [List.replicate_succ, List.cons_append]
    exact ⟨ih.1, (Nat.zero_add _).trans ih.2⟩

private theorem retry_then_finish (session reissued : Bool) (n r : Nat) :
    let es := List.replicate r Input.fail ++ List.replicate (n+1) .ack ++ tail session
    run session (outputs reissued (n+1)) es = some .done ∧
      retries session (outputs reissued (n+1)) es = r := by
  induction r generalizing reissued with
  | zero => exact finish session reissued (n+1)
  | succ r ih =>
    simp only [List.replicate_succ (n := r), List.cons_append]
    refine ⟨(ih true).1, ?_⟩
    change 1 + retries session (outputs true (n+1)) _ = r+1
    rw [(ih true).2, Nat.add_comm]

theorem attainable (p : Stream.Plan) (jobs : 0 < p.jobs) (total : 0 < p.total) (r : Nat) :
    ∃ s es, Stream.Reached p s ∧ Failure.enabled s 0 .effect = true ∧
      run p.session (outputs false (pending p.session s)) es = some .done ∧
      retries p.session (outputs false (pending p.session s)) es = r ∧
      es.length = limit p + r := by
  obtain ⟨s, path, enabled, peak⟩ := Stream.peak_failure p jobs total
  have size : pending p.session s = 2 * min p.jobs p.total := by
    simp only [Failure.cost, Team.finalCost, ite_true] at peak
    unfold pending
    omega
  obtain ⟨n, eq⟩ : ∃ n, pending p.session s = n+1 := ⟨pending p.session s - 1, by omega⟩
  refine ⟨s, List.replicate r .fail ++ List.replicate (n+1) .ack ++ tail p.session,
    path, enabled, ?_⟩
  rw [eq]
  obtain ⟨done, count⟩ := retry_then_finish p.session false n r
  refine ⟨done, count, ?_⟩
  cases h : p.session <;> simp [limit, tail, h] <;> omega

theorem delivery_max (session : Bool) :
    let m := Mode.diagnostic .delivery
    (∀ es t, run session m es = some t → es.length ≤ 3) ∧
    run session m [.fail, .fail, .delivery] = some .done := by
  refine ⟨?_, rfl⟩
  intro es t ok
  have h := bound ok
  rw [no_more_retries ok (by decide), Nat.add_zero] at h
  exact Nat.le_trans (Nat.le_add_right _ _) h

end HoiminOracle.WorkerSettlement.Recovery
