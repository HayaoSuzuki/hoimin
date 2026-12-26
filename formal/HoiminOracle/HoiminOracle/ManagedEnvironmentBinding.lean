import HoiminOracle.ManagedEnvironmentClaims
import HoiminOracle.EnvironmentCleanupAdmission

namespace HoiminOracle.ManagedEnvironment.Binding

open Contention (Command State issuer)
open EnvironmentDisposal.CleanupAdmission (Request refresh)

-- Classify keys by Rust's ASCII case-insensitive comparison before
-- reasoning about the map. A variant is any noncanonical spelling.
inductive Field where
  | worker | runId | mutant | handle
  deriving DecidableEq, Repr

inductive Key where
  | canonical (field : Field)
  | variant (field : Field) (spelling : String)
  | other (name : String)
  deriving DecidableEq, Repr

abbrev Env := Key → Option String

structure Context where
  effect : Nat
  root : String
  runId : String
  mutant : Option String
  memory : Nat
  processes : Nat
  deriving DecidableEq, Repr

-- Distinguish the hook's cwd from the worker root used for identity.
structure Payload where
  effect : Nat
  cwd : String
  root : String
  runId : String
  mutant : Option String
  memory : Nat
  processes : Nat
  deriving DecidableEq, Repr

def prepare (project : String) (c : Context) (hook : Bool) : Payload :=
  let v := commandView project c.root c.mutant hook
  ⟨c.effect, v.cwd, v.root, c.runId, v.mutant, c.memory, c.processes⟩

def identity (env : Env) (p : Payload) : Env
  | .canonical .worker => some p.root
  | .canonical .runId => some p.runId
  | .canonical .mutant => p.mutant
  | .canonical .handle | .variant .. => none
  | .other key => env (.other key)

def bind (env : Env) (name : String) : Env
  | .canonical .handle => some name
  | key => env key

def install (env : Env) (p : Payload) (name : Option String) : Env :=
  match name with
  | none => identity env p
  | some id => bind (identity env p) id

variable {project : String} {c : Context} {env : Env} {p : Payload} {name : Option String}

theorem fields (project : String) (c : Context) (env : Env) (hook : Bool)
    (name : Option String) :
    let v := install env (prepare project c hook) name
    v (.canonical .worker) = some c.root ∧ v (.canonical .runId) = some c.runId ∧
    v (.canonical .mutant) = (if hook then none else c.mutant) ∧ v (.canonical .handle) = name := by
  cases name <;> cases hook <;> exact ⟨rfl, rfl, rfl, rfl⟩

theorem aliases (f : Field) (spelling : String) :
    install env p name (.variant f spelling) = none := by cases name <;> rfl

theorem unrelated (key : String) : install env p name (.other key) = env (.other key) := by
  cases name <;> rfl

theorem overwrite (first last : Payload) (old current : Option String) :
    install (install env first old) last current = install env last current := by
  funext key
  cases key with
  | canonical field => cases field <;> cases current <;> rfl
  | variant => cases current <;> rfl
  | other => cases current <;> cases old <;> rfl

-- Binding first always loses the ID when identity metadata is replaced.
theorem wrong_order (id : String) :
    identity (bind env id) p (.canonical .handle) ≠ install env p (some id) (.canonical .handle) :=
  nofun

-- Store a hook snapshot on creation. A reset uses the current test
-- context and the first allocation's opaque name. Destroy keeps both
-- the name and the parameters captured on that first allocation.
structure Hook where
  payload : Payload
  handle : String
  deriving DecidableEq, Repr

variable {k : Nat} {a : Fin k → Nat} {w : Nat} {i : Fin k} {s : State k}
  {cs : List (Command k)}

def saved (a : Fin k → Nat) (project : String) (request : Fin k → Context)
    (draw : Fin k → String) (w : Nat) (cs : List (Command k)) : Option Hook :=
  (issuer a w cs).map fun j => ⟨prepare project (request j) true, draw j⟩

def reset (saved : Hook) (project : String) (current : Context) : Hook :=
  { saved with payload := prepare project current true }

theorem original (path : Contention.run a {} cs = some s) (source : issuer a w cs = some i)
    (request : Fin k → Context) (draw : Fin k → String) (later : List (Command k)) :
    saved a project request draw w (cs ++ later) =
      some ⟨prepare project (request i) true, draw i⟩ := by
  simp [saved, Contention.retained path source]

theorem distinct_workers {u : Nat} {j : Fin k}
    (path : Contention.run a {} cs = some s)
    (one : issuer a w cs = some i) (two : issuer a u cs = some j) (different : w ≠ u)
    (draw : Fin k → String) (fresh : ∀ x y, draw x = draw y → x = y) :
    draw i ≠ draw j := by
  intro same
  obtain rfl := fresh i j same
  exact different ((Contention.origin_worker path one).symm.trans (Contention.origin_worker path two))

theorem reset_identity (project : String) (h : Hook) (current : Context) :
    let r := reset h project current
    r.handle = h.handle ∧ r.payload.root = current.root ∧ r.payload.cwd = project ∧
      r.payload.runId = current.runId ∧ r.payload.mutant = none ∧
      r.payload.effect = current.effect ∧ r.payload.memory = current.memory ∧
      r.payload.processes = current.processes := by
  exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem refreshes (r : Request Hook) (deadlines : List Nat) (last : Nat) :
    (deadlines ++ [last]).foldl refresh r = { r with signals := ⟨0, 0⟩, deadline := last } := by
  induction deadlines generalizing r with
  | nil => rfl
  | cons d ds ih => exact ih (refresh r d)

theorem cleanup (path : Contention.run a {} cs = some s) (source : issuer a w cs = some i)
    (request : Fin k → Context) (draw : Fin k → String) (later : List (Command k))
    (r : Request Hook) (captured : saved a project request draw w (cs ++ later) = some r.payload)
    (deadlines : List Nat) (last : Nat) :
    ((deadlines ++ [last]).foldl refresh r).payload =
      ⟨prepare project (request i) true, draw i⟩ := by
  rw [refreshes]
  exact Option.some.inj (captured.symm.trans (original path source request draw later))

end HoiminOracle.ManagedEnvironment.Binding
