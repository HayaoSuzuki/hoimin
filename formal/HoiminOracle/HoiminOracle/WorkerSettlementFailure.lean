import HoiminOracle.WorkerSettlementStreamProofs
import HoiminOracle.WorkerSettlementProgress

namespace HoiminOracle.WorkerSettlement.Failure

inductive Kind | effect | delivery
  deriving Repr, DecidableEq

-- A slot identifies its original request at the instant of failure.
-- Later requests may use the same physical worker with a new effect ID.
def pending (s : Stream.State) (i : Nat) : Bool :=
  match s.slots[i]? with
  | none | some .idle => false
  | _ => true

def output (s : Stream.State) (i : Nat) : Bool :=
  match s.slots[i]? with
  | some (.busy id) => s.team.workers[id]?.any fun w =>
    match w.phase with
    | .starting | .finishing _ | .reuseStart .. | .reuseFinish ..
    | .drainStart | .drainFinish _ => true
    | _ => false
  | _ => false

def enabled (s : Stream.State) (i : Nat) (kind : Kind) : Bool :=
  s.team.mode == .active && pending s i && (kind == .effect || output s i)

inductive Late | duplicate | retired
  deriving Repr, DecidableEq

def retry (s : Stream.State) (failed original : Nat) : Option Late :=
  if pending s original then
    some (if original = failed then .duplicate else .retired)
  else none

-- An ordinary failure stops admission immediately. Use the team drain
-- on the delivered prefix, with its pre-cleanup gate emitting the failure
-- diagnostic in place of original verification. A delivery failure
-- abandons the outstanding requests without withdrawing their journals.
inductive Delivery | diagnostic | cleanup | done
  deriving Repr, DecidableEq

inductive State
  | effect (team : Team.State)
  | delivery (workers : List Team.Worker) (stage : Delivery)
  deriving Repr, DecidableEq

def State.workers : State → List Team.Worker
  | .effect t => t.workers
  | .delivery ws _ => ws

inductive Request | drain | diagnostic | cleanup | report | closeSession | done | invalid
  deriving Repr, DecidableEq

def request : State → Request
  | .delivery _ .diagnostic => .diagnostic
  | .delivery _ .cleanup => .cleanup
  | .delivery _ .done => .done
  | .effect t =>
    match t.mode with
    | .draining => .drain
    | .verify => .diagnostic
    | .cleanup => .cleanup
    | .report => .report
    | .closeSession => .closeSession
    | .done => .done
    | _ => .invalid

def start (session : Bool) (s : Stream.State) : Kind → State
  | .effect => .effect (Team.withdraw session { s.team with exhausted := true })
  | .delivery => .delivery s.team.workers .diagnostic

def respond (session : Bool) : State → Option State
  | .effect t => (Team.respond session t).map .effect
  | .delivery ws .diagnostic => some (.delivery ws .cleanup)
  | .delivery ws .cleanup => some (.delivery ws .done)
  | .delivery _ .done => none

def advance (session : Bool) : Nat → State → Option State
  | 0, a => some a
  | n+1, a => (respond session a).bind (advance session n)

def cost (session : Bool) (s : Stream.State) : Kind → Nat
  | .effect => Team.finalCost session true +
      Team.remaining (s.team.workers.map (Team.Worker.withdraw session))
  | .delivery => 2

-- A callback for the failed request is a duplicate. Every other
-- outstanding request at the failure boundary has been retired.
theorem callbacks {s : Stream.State} {i : Nat} {k : Kind} (ok : enabled s i k = true) :
    retry s i i = some .duplicate ∧
    ∀ j, pending s j = true → j ≠ i → retry s i j = some .retired := by
  simp [enabled] at ok
  exact ⟨by simp [retry, ok.1.2], fun j active other => by simp [retry, active, other]⟩

theorem delivery (session : Bool) (s : Stream.State) :
    let a := start session s .delivery
    request a = .diagnostic ∧ a.workers = s.team.workers ∧
    ∃ b c, respond session a = some b ∧ request b = .cleanup ∧
      b.workers = s.team.workers ∧ respond session b = some c ∧ request c = .done ∧
      c.workers = s.team.workers ∧ respond session c = none ∧
      advance session (cost session s .delivery) a = some c :=
  ⟨rfl, rfl, _, _, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Failure
