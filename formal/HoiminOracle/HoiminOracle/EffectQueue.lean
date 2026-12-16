import HoiminOracle.CompletionRefinement
import HoiminOracle.EffectRoutingProofs

namespace HoiminOracle.EffectQueue

open Completion (Command Ledger Journal Represents Slot)
open EffectRouting (Effect Offer)

structure Item where
  kind : Effect
  id : Nat
  deriving DecidableEq, Repr

def live (s : Ledger) (x : Item) : Bool := (s.pending x.id).isSome

def offer (s : Ledger) (x : Item) (prepared : Bool) : Offer :=
  ⟨x.kind, x.id, live s x, prepared⟩

-- Linearize each successful transition as accepted completion, possible
-- retirement, and fresh issues in allocation order. The shell can prune
-- the old queue before appending the new batch. Work abstracts the reply
-- check, independently of which scheduler route carries the payload.
inductive Trace : Ledger → List Item → List Command → List Offer → Ledger → List Item → Prop where
  | nil (s q) : Trace s q [] [] s q
  | issue {s q cs os t r kind w} (room : s.next < Completion.limit)
      (rest : Trace (s.issue w) (q ++ [⟨kind, s.next⟩]) cs os t r) :
      Trace s q (.issue w :: cs) os t r
  | complete {s q cs os t r id reply} (ok : s.classify id reply = .ok)
      (rest : Trace (s.finish id) q cs os t r) :
      Trace s q (.complete id reply :: cs) os t r
  | retire {s q cs os t r} (rest : Trace s.retire q cs os t r) :
      Trace s q (.retire :: cs) os t r
  | sweep {s q cs os t r} (rest : Trace s (q.filter (live s)) cs os t r) :
      Trace s q cs os t r
  -- A pop followed by push_front restores the same entry before the
  -- next machine transition. It does not submit a request.
  | retry {s x q cs os t r} (rest : Trace s (x :: q) cs os t r) :
      Trace s (x :: q) cs os t r
  -- Stale entries become skipped offers in the routing projection.
  | take {s x q cs os t r prepared} (rest : Trace s q cs os t r) :
      Trace s (x :: q) cs (offer s x prepared :: os) t r

variable {s t : Ledger} {q r : List Item} {cs : List Command} {os : List Offer}

-- A retirement removes every pending slot at once, including in-flight
-- requests. Completions above the cursor floor also stay absent.
theorem Trace.absent (h : Trace s q cs os t r) {i : Nat}
    (old : i < s.next) (gone : s.pending i = none) :
    i ∉ os.filterMap Offer.target ∧ t.pending i = none ∧ i < t.next := by
  induction h with
  | nil => exact ⟨by simp, gone, old⟩
  | issue room _ ih =>
    exact ih (Nat.lt_succ_of_lt old) (by simp [Ledger.issue, Nat.ne_of_lt old, gone])
  | complete ok _ ih => exact ih old (by simp [Ledger.finish, gone])
  | retire _ ih => exact ih old rfl
  | sweep _ ih | retry _ ih => exact ih old gone
  | @take s x q cs os t r prepared _ ih =>
    obtain ⟨miss, final, lt⟩ := ih old gone
    refine ⟨?_, final, lt⟩
    by_cases id : x.id = i
    · simp [Offer.target, Offer.eligible, offer, live, id, gone, miss]
    · simp [List.mem_filterMap, Offer.target, offer, id] at miss ⊢
      grind

-- At every dequeue, the pending bit agrees with a prefix of the
-- uncompressed completion journal. No floor or gap test occurs here.
def Recorded (j : Journal) (cs : List Command) (o : Offer) : Prop :=
  ∃ pre post, cs = pre ++ post ∧
    o.pending = (((Completion.run Journal.step j pre).1.slot o.id).work).isSome

private theorem preceding {j : Journal} {c : Command} {o : Offer}
    (record : Recorded (j.step c).1 cs o) : Recorded j (c :: cs) o := by
  obtain ⟨pre, post, rfl, eq⟩ := record
  exact ⟨c :: pre, post, rfl, eq⟩

theorem Trace.recorded (h : Trace s q cs os t r) {j : Journal} (rep : Represents s j) :
    ∀ o ∈ os, Recorded j cs o := by
  induction h generalizing j with
  | nil => simp
  | @issue s q cs os t r kind w room _ ih =>
    intro o mem
    apply preceding
    simpa [Journal.step, rep.next, Nat.ne_of_lt room] using ih (rep.issue w room) o mem
  | @complete s q cs os t r id reply ok _ ih =>
    intro o mem
    rw [rep.classify] at ok
    apply preceding
    simpa [Journal.step, ok] using ih (rep.finish ok) o mem
  | retire _ ih => exact fun o mem => preceding (ih rep.retire o mem)
  | sweep _ ih | retry _ ih => exact ih rep
  | @take s x q cs os t r prepared _ ih =>
    intro o mem
    rcases List.mem_cons.mp mem with rfl | tail
    · exact ⟨[], cs, rfl, congrArg Option.isSome (rep.pending x.id)⟩
    · exact ih rep o tail

end HoiminOracle.EffectQueue
