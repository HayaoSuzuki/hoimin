import HoiminOracle.WorkerSettlementRecoveryInterruptJournals
import HoiminOracle.WorkerSettlementRecoveryInterruptBound

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Policy

-- A conditional restriction motivated by the shell after stop_signalled.
-- The disk monitor can still interrupt once. Report errors are delivery
-- failures. Verification, unlike an output, can fail generically.
def allowed (s : State) : Event → Bool
  | .stop c => newDisk s c
  | .reply .fail => match s.stage with | .verify .. => true | _ => false
  | .reply _ => true

def accepts : State → List Event → Bool
  | _, [] => true
  | s, e :: es => allowed s e && (step s e).any (fun t => accepts t es)

variable {s t : State} {e : Event} {es : List Event}

private theorem charge (ok : step s e = some t) (policy : allowed s e = true) :
    extra s e + (if t.disk then 0 else 1) ≤ (if s.disk then 0 else 1) ∧
      (t.stage.broken = false → abandoned s e = 0) := by
  rcases s with ⟨stage, disk, cancelled⟩
  cases e with
  | stop c =>
    cases c <;> cases disk <;> simp [allowed, newDisk] at policy
    cases stage <;> simp [step, interrupt] at ok
    all_goals subst t; simp [extra, abandoned, discarded]
  | reply i =>
    cases stage
    case' diskFinal _ saved => cases saved
    all_goals cases i <;> simp [step, respond, allowed] at ok policy
    all_goals subst t; simp [extra, abandoned, discarded, Stage.broken]

theorem charges (ok : run s es = some t) (policy : accepts s es = true) :
    tally extra s es + (if t.disk then 0 else 1) ≤ (if s.disk then 0 else 1) ∧
      (t.stage.broken = false → tally abandoned s es = 0) := by
  induction es generalizing s with
  | nil => cases ok; simp [tally]
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    simp [accepts, first] at policy
    obtain ⟨le, keep⟩ := charge first policy.1
    obtain ⟨more, suffix⟩ := ih rest policy.2
    simp [tally, first]
    refine ⟨by omega, fun good => ?_⟩
    have sticky := (accounting rest).2
    have unbroken : u.stage.broken = false := by
      cases h : u.stage.broken
      · rfl
      · simp [sticky h] at good
    simp [keep unbroken, suffix good]

theorem bounded {p : Stream.Plan} {a : Stream.State} {b : Bool}
    {tail : List Late.Event} {prior last : Option Nat} {m : Mode}
    (path : Stream.Reached p a) (active : a.team.mode = .active)
    (ok : run (initial .effect (pending p.session a)) es = some t)
    (policy : accepts (initial .effect (pending p.session a)) es = true)
    (clean : t.stage = .cleanup b)
    (later : Late.execute p.session (.cleanup b) prior tail = some (m, last)) :
    replies es + (Late.replies tail).length + rank p.session m ≤
      limit p + (if t.disk then 2 else 0) := by
  have le := (charges ok policy).1
  have res := stream_bound path active ok clean later
  simp only [initial, ite_false, Bool.false_eq_true] at le res
  cases h : t.disk <;> simp [h] at le res ⊢ <;> omega

theorem intact {p : Stream.Plan} {a : Stream.State} (path : Stream.Reached p a)
    (ok : run (initial .effect (pending p.session a)) es = some t)
    (policy : accepts (initial .effect (pending p.session a)) es = true)
    (clean : t.stage = .cleanup false) :
    let s := initial .effect (pending p.session a)
    ∃ u : Team.State, Failure.advance p.session (tally accepted s es)
      (Failure.start p.session a .effect) = some (.effect u) ∧
      u.workers.map Failure.evidence = a.team.workers.map Failure.evidence ∧
      ∀ w ∈ u.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
        w.log.counts.length = 1 := by
  obtain ⟨u, ran, same, _, done⟩ := journals path ok
  exact ⟨u, ran, same, done (by rw [clean]; rfl) ((charges ok policy).2 (by rw [clean]; rfl))⟩

-- The extra two replies can both occur at the final diagnostic, when
-- the disk diagnostic succeeds but the resulting verification fails.
def worst (n : Nat) : List Event :=
  List.replicate n (.reply .ack) ++ [.stop .disk, .reply .ack, .reply .fail, .reply .ack]

private theorem witness (n : Nat) :
    let s := initial .effect n
    accepts s (worst n) = true ∧ run s (worst n) = some { stage := .cleanup false, disk := true } ∧
      replies (worst n) = n + 3 := by
  induction n with
  | zero => exact ⟨rfl, rfl, rfl⟩
  | succ n ih =>
    simp only [worst, List.replicate_succ, List.cons_append]
    exact ⟨ih.1, ih.2.1, (congrArg (1 + ·) ih.2.2).trans (by omega)⟩

def suffixEvents (session : Bool) : List Late.Event :=
  [.reply .defer, .reply .ack, .reply .ack] ++ if session then [.reply .ack] else []

theorem attainable (p : Stream.Plan) (jobs : 0 < p.jobs) (total : 0 < p.total) :
    ∃ a : Stream.State, Stream.Reached p a ∧ Failure.enabled a 0 .effect = true ∧
      let s := initial .effect (pending p.session a)
      let history := worst (pending p.session a)
      let tail := suffixEvents p.session
      accepts s history = true ∧ run s history = some { stage := .cleanup false, disk := true } ∧
      Late.execute p.session (.cleanup false) (some 0) tail = some (.done, some 0) ∧
      replies history + (Late.replies tail).length = limit p + 2 := by
  obtain ⟨a, path, enabled, peak⟩ := Stream.peak_failure p jobs total
  obtain ⟨yes, ran, cost⟩ := witness (pending p.session a)
  refine ⟨a, path, enabled, yes, ran, ?_, ?_⟩
  · cases p.session <;> rfl
  · rw [cost]
    simp only [Failure.cost, Team.finalCost, ite_true] at peak
    cases h : p.session <;> simp [h, limit, pending, suffixEvents, Late.replies] at * <;> omega

theorem delivery {session : Bool} {n : Nat} {b : Bool}
    {tail : List Late.Event} {prior last : Option Nat} {m : Mode}
    (ok : run (initial .delivery n) es = some t)
    (policy : accepts (initial .delivery n) es = true)
    (clean : t.stage = .cleanup b)
    (later : Late.execute session (.cleanup b) prior tail = some (m, last)) :
    b = true ∧ replies es + (Late.replies tail).length + rank session m ≤
      3 + (if t.disk then 2 else 0) := by
  have broken := (accounting ok).2 rfl
  rw [clean] at broken
  change b = true at broken
  subst b
  refine ⟨rfl, ?_⟩
  have le := (charges ok policy).1
  have left := bound ok
  have right := Late.bound_with_stops later
  rw [no_more_retries (Late.erase later) (by simp [Mode.ordinal])] at right
  cases h : t.disk <;>
    simp [initial, clean, h, credit, Stage.rank, rank] at left right le ⊢ <;> omega

def deliveryTail : List Late.Event := [.reply .defer, .reply .ack]

theorem delivery_peak (session : Bool) (n : Nat) :
    let s := initial .delivery n
    let es := worst 0
    accepts s es = true ∧ run s es = some { stage := .cleanup true, disk := true } ∧
      Late.execute session (.cleanup true) (some 0) deliveryTail = some (.done, some 0) ∧
      replies es + (Late.replies deliveryTail).length = 5 :=
  ⟨rfl, rfl, rfl, rfl⟩

-- If the adapter reports an ordinary error on the disk output, it can
-- bypass every remaining candidate and still allow the final report.
theorem unrestricted_disk_failure (n : Nat) :
    let s := initial .effect (n+1)
    let es := [Event.stop .disk, .reply .fail]
    run s es = some { stage := .cleanup false, disk := true } ∧
      tally abandoned s es = n+1 ∧ accepts s es = false :=
  ⟨rfl, (Nat.zero_add _).trans (Nat.add_zero _), rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Policy
