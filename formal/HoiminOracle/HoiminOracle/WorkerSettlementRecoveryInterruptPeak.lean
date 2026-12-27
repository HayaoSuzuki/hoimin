import HoiminOracle.WorkerSettlementRecoveryInterruptBound

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt

-- A worst case can use each allowance independently. Delay every first
-- candidate response, reissue one output, then interrupt diagnostics.
def checks (d : Nat) : List Event :=
  (List.replicate d cycle).flatten ++ [.reply .ack]

def drain (n d : Nat) : List Event :=
  List.replicate n (.reply .ack) ++ checks d

def prefixEvents (disk : Bool) (n r d : Nat) : List Event :=
  List.replicate r (.reply .fail) ++
    (if disk then [.stop .disk, .reply .ack] else []) ++ drain n d

def suffixEvents (session : Bool) : List Late.Event :=
  [.reply .defer, .reply .fail, .reply .ack] ++ if session then [.reply .fail] else []

private def cleans (s : State) (es : List Event) (disk : Bool) (count cost : Nat) : Prop :=
  run s es = some { stage := .cleanup false, disk } ∧ replies es = count ∧ tally extra s es = cost

private theorem verify (disk : Bool) (why : Source) (d : Nat) :
    cleans { stage := .notice why false none, disk } (checks d) disk (d+1) d := by
  induction d generalizing why with
  | zero => exact ⟨rfl, rfl, rfl⟩
  | succ d ih =>
    have h := ih .verification
    simp only [checks, List.replicate_succ, List.flatten_cons, List.append_assoc]
    cases disk <;>
      refine ⟨h.1, (congrArg (1 + ·) h.2.1).trans (Nat.add_comm _ _), ?_⟩
    all_goals exact (congrArg (1 + ·) ((Nat.zero_add _).trans h.2.2)).trans (Nat.add_comm _ _)

private theorem drain_cost (disk reissued : Bool) (n d : Nat) :
    cleans { stage := outputs reissued n, disk } (drain n d) disk (n+(d+1)) d := by
  induction n with
  | zero => rw [Nat.zero_add]; exact verify disk (reason reissued) d
  | succ n ih =>
    simp only [drain, List.replicate_succ, List.cons_append]
    refine ⟨ih.1, ?_, (Nat.zero_add _).trans ih.2.2⟩
    exact (congrArg (1 + ·) ih.2.1).trans (by omega)

private theorem prefix_cost (disk reissued : Bool) (n r d : Nat) :
    cleans { stage := .drain n reissued } (prefixEvents disk (n+1) r d)
      disk (n+1+(d+1)+r+(if disk then 1 else 0)) (r+d) := by
  induction r generalizing reissued with
  | zero =>
    rw [Nat.zero_add]
    have h := drain_cost disk reissued (n+1) d
    cases disk
    · exact h
    · exact ⟨h.1, (congrArg (1 + ·) h.2.1).trans (Nat.add_comm _ _),
        (Nat.zero_add _).trans ((Nat.zero_add _).trans h.2.2)⟩
  | succ r ih =>
    have h := ih true
    simp only [prefixEvents, List.replicate_succ, List.cons_append]
    exact ⟨h.1, (congrArg (1 + ·) h.2.1).trans (by omega),
      (congrArg (1 + ·) h.2.2).trans (by omega)⟩

theorem attainable (p : Stream.Plan) (jobs : 0 < p.jobs) (total : 0 < p.total)
    (disk : Bool) (r d : Nat) :
    ∃ a : Stream.State, Stream.Reached p a ∧ Failure.enabled a 0 .effect = true ∧
      let s := initial .effect (pending p.session a)
      let es := prefixEvents disk (2 * min p.jobs p.total) r d
      let tail := suffixEvents p.session
      run s es = some { stage := .cleanup false, disk } ∧ tally extra s es = r+d ∧
      Late.execute p.session (.cleanup false) none tail = some (.done, none) ∧
      replies es + (Late.replies tail).length = limit p + (if disk then 1 else 0) + (r+d) := by
  obtain ⟨a, path, enabled, peak⟩ := Stream.peak_failure p jobs total
  have size : pending p.session a = 2 * min p.jobs p.total := by
    simp only [Failure.cost, Team.finalCost, ite_true] at peak
    unfold pending
    omega
  obtain ⟨n, eq⟩ : ∃ n, 2 * min p.jobs p.total = n+1 := ⟨2 * min p.jobs p.total - 1, by omega⟩
  refine ⟨a, path, enabled, ?_⟩
  dsimp only
  rw [size, eq]
  have h := prefix_cost disk false n r d
  refine ⟨h.1, h.2.2, ?_, ?_⟩
  · cases p.session <;> rfl
  · rw [h.2.1]
    unfold limit
    cases p.session <;> simp [suffixEvents, Late.replies] <;> omega

end HoiminOracle.WorkerSettlement.Recovery.Interrupt
