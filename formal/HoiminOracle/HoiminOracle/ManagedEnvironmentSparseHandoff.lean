import HoiminOracle.ManagedEnvironmentSparse
import HoiminOracle.ManagedEnvironmentRouting
import HoiminOracle.ManagedEnvironmentBinding
import HoiminOracle.EnvironmentOrphanSettlement

namespace HoiminOracle.ManagedEnvironment.Sparse

open Contention Contention.Interruption
open EnvironmentDisposal
open EnvironmentHandoff (ids start Settled)

variable {k n now deadline : Nat} {a : Fin k → Nat}
  {cs : List (Command k)} {xs : List (Input k)} {m : Model k}
  {r : Drain.Reads} {p : Pool.State} {draw : Fin k → String}

def name (a : Fin k → Nat) (cs : List (Command k)) (draw : Fin k → String)
    (j : Fin (keys a cs).length) := draw (ticket a cs j)

-- No freshness assumption on rejected requests or later resets.
def Fresh (a : Fin k → Nat) (cs : List (Command k)) (draw : Fin k → String) :=
  ∀ i ∈ sources a cs, ∀ j ∈ sources a cs, draw i = draw j → i = j

theorem distinct (fresh : Fresh a cs draw) : Report.Distinct (name a cs draw) := by
  intro i j same
  have eq : ticket a cs i = ticket a cs j :=
    fresh _ (List.get_mem ..) _ (List.get_mem ..) same
  rcases Nat.lt_trichotomy i.val j.val with lt | e | gt
  · have ne := Nat.ne_of_lt (strict (a := a) (cs := cs) i j lt)
    exact False.elim (ne (congrArg a eq))
  · exact Fin.ext e
  · exact False.elim (Nat.ne_of_lt (strict (a := a) (cs := cs) j i gt) (congrArg a eq.symm))

theorem attribution {s : ManagedSelection.State} {ctx : Fin k → Routing.Context}
    (path : execute a {} xs = some m) (assigned : Routing.Assigned s ctx a xs)
    (project : String) (request : Fin k → Binding.Context) (draw : Fin k → String)
    (j : Fin (keys a (xs.flatMap encode)).length) (later : List (Command k)) :
    let cs := xs.flatMap encode
    let i := ticket a cs j
    let w := (keys a cs).get j
    s.name ≠ .plain ∧ (∃ origin, ctx i = .test origin w) ∧
    Binding.saved a project request draw w (cs ++ later) =
      some ⟨Binding.prepare project (request i) true, name a cs draw j⟩ := by
  have source := (ticket_at j).2
  obtain ⟨named, _, role⟩ := Routing.claimant path assigned (List.mem_of_head? source)
  exact ⟨named, role, Binding.original (from_empty path).1 source request draw later⟩

theorem reported (fresh : Fresh a cs draw) (s : Orphan.Model (keys a cs).length)
    (j : Fin (keys a cs).length) (value : EnvironmentDisposal.Issue) :
    (name a cs draw j, value) ∈ Report.collect (name a cs draw) (Orphan.raw s) ↔
      Orphan.issue s j = some value := by
  rw [Report.contains_iff]
  constructor
  · rintro ⟨i, same, issue⟩
    obtain rfl := distinct fresh i j same
    exact issue
  · exact fun issue => ⟨j, rfl, issue⟩

-- Indices increase in the filtered report, even if successful peers
-- between two issues have been omitted and the names sort differently.
theorem report_order (s : Orphan.Model (keys a cs).length) :
    (Report.rows (Orphan.raw s)).Pairwise
      (fun x y => a (ticket a cs x.1) < a (ticket a cs y.1)) :=
  (Report.ordered _).imp fun h => strict _ _ h

private theorem initial (path : execute a {} xs = some m)
    (ok : Drain.authorize n (snapshot n (view m)) r now deadline = some p) :
    EnvironmentHandoff.Global.Initial n p ∧ Pool.Valid n p := by
  have empty (w) (hw : w < n) (missing : w ∉ ids n p) : (view m).slots w = .unused := by
    exact Classical.byContradiction fun used => missing ((table (from_empty path).1 ok w hw).mpr used)
  unfold Drain.authorize at ok
  split at ok <;> try contradiction
  have valid := Pool.preserves (counted n (view m)) ok
  simp [Pool.next] at ok
  obtain ⟨_, rfl⟩ := ok
  exact ⟨⟨rfl, empty⟩, valid⟩

open EnvironmentHandoff.Global

-- Replay the entire cleanup trace on the pool, including nonadjacent
-- workers, interrupted reservations and missing callbacks. Keep the
-- worker key list fixed at the original drain.
structure Result (n : Nat) (p q : Pool.State) (ws : List Nat)
    (es : List (Orphan.Event ws.length)) (t : Orphan.Model ws.length)
    (label : Fin ws.length → String) : Prop where
  history : Pool.run n p (translate ws (Orphan.log es)) = some q
  idle : q.active = 0
  untouched : ∀ w, w ∉ ws → q.slots w = p.slots w
  complete : Complete n q ↔ Settled t.retry.pool
  physical : Settled (Orphan.raw t) ↔ Complete n q ∧ Orphan.complete t
  clean : Clean n q ↔ Report.collect label (Orphan.raw t) = []
  accounting : Complete n q → ∀ j,
    ((Orphan.log es).flatMap (EnvironmentHandoff.events j)).count .destroy = 1 ∧
    Batch.registrations j (start _) (Orphan.log es) = (Orphan.log es).count (.cutoff j) + 1 ∧
    (q.slots (ws.get j) = .done ↔ Orphan.issue t j = none) ∧
    (q.slots (ws.get j) = .leaked ↔ (Orphan.issue t j).isSome)

private theorem replay {ws : List Nat} (table : ids n p = ws) (prior : Initial n p)
    (valid : Pool.Valid n p) {es : List (Orphan.Event ws.length)} {t : Orphan.Model ws.length}
    (path : Orphan.play { retry := { pool := start _ } } es = some t)
    (label : Fin ws.length → String) : ∃ q, Result n p q ws es t label := by
  subst ws
  have sound := Orphan.sound (by simp [Orphan.Sound]) path
  obtain ⟨q, run, align⟩ := refinement_all prior.1 (Orphan.projects path)
  have done := complete_iff prior align
  have idle := (Pool.run_valid valid run).2 align.drained
  refine ⟨q, run, idle, align.other, done, ?_, ?_, fun complete j => ?_⟩
  · rw [Orphan.settled, done]
  · rw [clean_iff prior align, Report.empty_iff]
    exact forall_congr' fun j => (Orphan.no_error sound j).symm
  · rw [align.selected]
    exact Orphan.handoff (EnvironmentHandoff.eligible j).2 path (done.mp complete) j

theorem lifecycle (path : execute a {} xs = some m)
    (ok : Drain.authorize n (snapshot n (view m)) r now deadline = some p)
    (cover : ∀ j, issuer a (a j) (xs.flatMap encode) = some j → a j < n)
    {es : List (Orphan.Event (keys a (xs.flatMap encode)).length)} {t}
    (cleanup : Orphan.play { retry := { pool := start _ } } es = some t)
    (draw : Fin k → String) :
    ∃ q, Result n p q (keys a (xs.flatMap encode)) es t (name a (xs.flatMap encode) draw) := by
  obtain ⟨prior, valid⟩ := initial path ok
  exact replay ((exact_iff path ok).mpr cover) prior valid cleanup _

private theorem present {i : Fin k} (h : i ∈ sources a cs) :
    ∃ j, ticket a cs j = i := by
  obtain ⟨j, rfl⟩ := List.mem_iff_get.mp h
  exact ⟨⟨j.val, by simp [keys]⟩, rfl⟩

-- One cutoff is enough to distinguish two rows with the same name.
-- This history is legal even if every other command is still active.
private theorem separate (i j : Fin n) (ne : i ≠ j) :
    ∃ es t, Orphan.play { retry := { pool := start n } } es = some t ∧
      Orphan.issue t i = some .deferred ∧ Orphan.issue t j = some .awaitingReceipt := by
  let s : Orphan.Model n := { retry := { pool := start n } }
  have due : Batch.pending (start n) := by
    exact List.any_eq_true.mpr ⟨i, List.mem_finRange _, rfl⟩
  obtain ⟨q, grant⟩ : ∃ q, Orphan.advance s (.normal (.batch (.submit true))) = some q := by
    rw [← Option.isSome_iff_exists]
    simp only [Orphan.advance, Orphan.encode, Option.isSome_map, Retry.submit_iff]
    exact ⟨rfl, rfl, rfl, trivial, by simp [s, start, Batch.busy], due⟩
  have created := Orphan.projects (s := s) (t := q) (es := [.normal (.batch (.submit true))])
    (by simp [Orphan.play, grant])
  have one : Batch.next (start n) (.submit true) = some q.retry.pool := by
    simpa [Orphan.log, Retry.commands, Orphan.encode, Batch.execute, s] using created
  obtain ⟨t, cut⟩ : ∃ t, Orphan.advance q (.normal (.batch (.cutoff i))) = some t := by
    simp [Orphan.advance, Orphan.encode, Retry.advance, Batch.next, Batch.enabled,
      EnvironmentHandoff.registers_all one i]
  let es : List (Orphan.Event n) := [.normal (.batch (.submit true)), .normal (.batch (.cutoff i))]
  have path : Orphan.play s es = some t := by simp [Orphan.play, es, grant, cut]
  have gone (x : Fin n) : t.gone x = false := by simpa [es, s] using Orphan.history path x
  refine ⟨es, t, path, ?_, ?_⟩ <;>
    simp [Orphan.visible, gone, Batch.snapshot, Batch.projection (Orphan.projects path),
      s, start, Orphan.log, Retry.commands, Orphan.encode, es, EnvironmentDisposal.run,
      Batch.project, Ne.symm ne, EnvironmentDisposal.step, EnvironmentDisposal.observe]

theorem fresh_iff :
    Fresh a cs draw ↔
      ∀ (es : List (Orphan.Event (keys a cs).length)) t,
        Orphan.play { retry := { pool := start _ } } es = some t → ∀ j,
          (name a cs draw j, .deferred) ∈ Report.collect (name a cs draw) (Orphan.raw t) ↔
            Orphan.issue t j = some .deferred := by
  constructor
  · exact fun fresh _ t _ j => reported fresh t j .deferred
  intro precise i hi j hj same
  obtain ⟨x, rfl⟩ := present hi
  obtain ⟨y, rfl⟩ := present hj
  by_cases eq : x = y
  · rw [eq]
  obtain ⟨es, t, path, first, second⟩ := separate x y eq
  have mem := Report.contains_iff (s := Orphan.raw t) (name := name a cs draw)
    (name a cs draw y) .deferred
  have wrong := (precise es t path y).mp (mem.mpr ⟨x, same, first⟩)
  simp [second] at wrong

end HoiminOracle.ManagedEnvironment.Sparse
