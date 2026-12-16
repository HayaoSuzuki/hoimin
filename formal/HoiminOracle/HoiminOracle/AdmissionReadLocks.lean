import HoiminOracle.AdmissionReadsCases

namespace HoiminOracle.AdmissionReads

-- Operational view of one mutex. A waiting caller sets the flag only
-- after acquiring the mutex. Settlement assumes the caller has returned.
structure Gate where
  held : Bool := false
  waiting : Bool := false
  flag : Bool := false
  deriving Repr, DecidableEq

def Gate.request (g : Gate) : Gate :=
  if g.held then { g with waiting := true } else { g with flag := true }

def Gate.join (g : Gate) : Gate :=
  { flag := g.flag || g.waiting }

-- Each snapshot follows requests at this checkpoint but precedes
-- the worker's operation. Acquisition at point k is visible at k+1.
def drive (lock arrival : Nat) : Nat → Gate
  | 0 => {}
  | n + 1 =>
    let previous := drive lock arrival n
    let current := if n = lock then { previous with held := true } else previous
    if arrival = n + 1 then current.request else current

def expected (lock arrival n : Nat) : Gate :=
  { held := decide (lock < n)
    waiting := decide (lock < arrival ∧ arrival ≤ n)
    flag := requested arrival (min n lock) }

theorem drive_eq (lock arrival n : Nat) : drive lock arrival n = expected lock arrival n := by
  induction n with
  | zero => simp [drive, expected, requested]; omega
  | succ n ih =>
    rw [drive, ih]
    by_cases arrives : arrival = n + 1 <;> simp only [arrives, ↓reduceIte] <;>
      by_cases same : n = lock <;> simp [expected, requested, same, Gate.request] <;> grind

theorem after_join (lock arrival n : Nat) :
    (drive lock arrival n).join = { flag := requested arrival n } := by
  rw [drive_eq]
  simp [Gate.join, expected, requested]
  grind

-- The two mutexes become held at different checkpoints. Comparing
-- the full observation catches a swap even if both flags stay unset.
def operational (r : Requests) (clock : Clock) (deadline : Nat) (p : Point) : Observation :=
  let external := drive Point.externalLock.index r.external p.index
  let token := drive Point.tokenLock.index r.token p.index
  ⟨p, external.held, token.held, external.flag, token.flag, decide (deadline ≤ clock p)⟩

theorem checkpoints (r : Requests) (clock : Clock) (deadline : Nat) :
    (points.take (last r clock deadline).index).map (operational r clock deadline) =
      trace r clock deadline := by
  unfold trace
  congr 1
  funext p
  simp only [operational, drive_eq, expected, observe, published, stopped]

theorem terminal (r : Requests) (clock : Clock) (deadline : Nat) :
    let n := (trace r clock deadline).length
    (drive Point.externalLock.index r.external n).join = { flag := requested r.external n } ∧
    (drive Point.tokenLock.index r.token n).join = { flag := requested r.token n } :=
  ⟨after_join .., after_join ..⟩

end HoiminOracle.AdmissionReads
