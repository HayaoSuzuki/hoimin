import HoiminOracle.ShellDrainProofs

namespace HoiminOracle.EffectRouting

open ShellDrain (State Path)
open CancellationPool (Action)

-- Only the discriminant participates in routing. In particular the
-- final report is handled specially after the serial route is selected.
inductive Effect where
  | analyzeFile | runBaseline | runMutant | observeRemainingBudget
  | preflight | createWorker | readCandidate | applyMutation
  | resetWorker | verifyOriginals | cleanup
  | resolveTargets | loadSession | lookupStoredResult | beginSession
  | persistResult | finishSession | emitOutput
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

def effects : List Effect :=
  [.analyzeFile, .runBaseline, .runMutant, .observeRemainingBudget,
   .preflight, .createWorker, .readCandidate, .applyMutation, .resetWorker,
   .verifyOriginals, .cleanup, .resolveTargets, .loadSession, .lookupStoredResult,
   .beginSession, .persistResult, .finishSession, .emitOutput]

theorem exhaustive (e : Effect) : e ∈ effects := by cases e <;> decide

theorem unique : effects.Nodup := by decide

inductive Route where
  | baseline | mutant | budget | blocking | serial
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

def route : Effect → Route
  | .runBaseline => .baseline
  | .runMutant => .mutant
  | .observeRemainingBudget => .budget
  | .preflight | .createWorker | .readCandidate | .applyMutation
  | .resetWorker | .verifyOriginals | .cleanup => .blocking
  | .resolveTargets | .analyzeFile | .loadSession | .lookupStoredResult
  | .beginSession | .persistResult | .finishSession | .emitOutput => .serial

def guarded : Effect → Bool
  | .analyzeFile | .runBaseline | .runMutant => true
  | _ => false

def worker (e : Effect) : Bool :=
  route e == .baseline || route e == .mutant

theorem worker_iff (e : Effect) :
    worker e = true ↔ e = .runBaseline ∨ e = .runMutant := by cases e <;> decide

theorem guards (e : Effect) :
    guarded e = true ↔ worker e = true ∨ e = .analyzeFile := by cases e <;> decide

-- Project queue handling onto the scheduler model. The lock decision
-- uses the gate at acquisition, including any intervening publication.
-- A worker preparation failure still consumes one disk admission.
structure Offer where
  kind : Effect
  id : Nat
  pending : Bool
  prepared : Bool

def attempt (s : State) (o : Offer) : Option (List Action × State) :=
  if s.pc ≠ .scheduling then none
  else if !o.pending || !guarded o.kind then some ([], s)
  else match DiskGuard.transition s.disk .dispatch with
    | none => some ([], { s with pc := .outer })
    | some d =>
      if worker o.kind && o.prepared then
        (CancellationPool.step s.gate (.dispatch o.id)).map fun g =>
          ([.dispatch o.id], ⟨if s.gate.published then .scheduling else .granted o.id, d, g⟩)
      else some ([], { s with disk := d })

-- A background step can consume a grant, publish cancellation or
-- record cleanup. It cannot issue a new dispatch on its own.
inductive History : State → List Offer → List Action → State → Prop where
  | nil (s) : History s [] [] s
  | offer {s o gs t os tail u} (ok : attempt s o = some (gs, t))
      (rest : History t os tail u) : History s (o :: os) (gs ++ tail) u
  | other {s gs t os tail u} (step : ShellDrain.Step s gs t)
      (skip : gs.any DispatchRegistration.dispatches = false)
      (rest : History t os tail u) : History s os (gs ++ tail) u

end HoiminOracle.EffectRouting
