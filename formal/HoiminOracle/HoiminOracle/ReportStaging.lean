import Std

namespace HoiminOracle.ReportStaging

structure Limits where
  decoded : Nat
  stored : Nat
  owned : Nat
  reserve : Nat
  deriving Repr

def standalone : Limits := ⟨3, 3, 6, 2⟩
def exporting : Limits := ⟨2, 2, 5, 2⟩

structure Sample where
  owned : Nat := 2
  pending : Nat := 0
  free : Nat := 4
  destinationPending : Nat := 0
  workspaceFree : Nat := 6
  known : Bool := true
  deriving Repr, DecidableEq, Hashable

def low : Sample := { free := 2 }
def samples : List Sample :=
  [{}, low, { destinationPending := 2 }, { owned := 4, pending := 1 }, { known := false }]

inductive Phase | writing | stopping | failed | published
  deriving Repr, DecidableEq, Hashable
inductive Error | decoded | stored | owned | destination | unknown | io | cancelled
  deriving Repr, DecidableEq, Hashable

structure State where
  phase : Phase := .writing
  decoded : Nat := 0
  staged : Nat := 0
  published : Nat := 0
  pending : Nat := 0
  sample : Sample := {}
  error : Option Error := none
  deriving Repr, DecidableEq, Hashable

inductive Action
  | feed (bytes : Nat) | reserve (bytes : Nat) (sample : Sample)
  | settle (written : Nat) (passed : Bool) | cancel | cleanup | publish
  deriving Repr, DecidableEq

def actions (s : State) : List Action :=
  ([1, 2, 4].flatMap fun n => Action.feed n :: samples.map (Action.reserve n)) ++
  [.settle s.pending true, .settle 0 false, .settle 1 false, .cancel, .cleanup, .publish]

def State.fail (s : State) (error : Error) :=
  { s with phase := .failed, error := some error }

def fits (limit : Limits) (staged bytes : Nat) (sample : Sample) :=
  decide (sample.owned + sample.pending + staged + bytes ≤ limit.owned)

def available (limit : Limits) (bytes : Nat) (sample : Sample) :=
  decide (sample.destinationPending + bytes + limit.reserve ≤ sample.free)

def step (limit : Limits) (s : State) (a : Action) : Option State := do
  match a with
  | .feed bytes =>
    guard (s.phase == .writing && s.pending == 0 && bytes > 0)
    if s.decoded + bytes > limit.decoded then return s.fail .decoded
    return { s with decoded := s.decoded + bytes }
  | .reserve bytes sample =>
    guard (s.phase == .writing && s.pending == 0 && bytes > 0)
    if s.staged + bytes > limit.stored then return s.fail .stored
    if !fits limit s.staged bytes sample then return s.fail .owned
    if !sample.known then return s.fail .unknown
    if !available limit bytes sample then return s.fail .destination
    return { s with pending := bytes, sample }
  | .settle written passed =>
    guard ((s.phase == .writing || s.phase == .stopping) && s.pending > 0 &&
      written ≤ s.pending && (!passed || written == s.pending))
    let t := { s with staged := s.staged + written, pending := 0, sample := {} }
    if s.phase == .stopping then return { t with phase := .failed }
    return if passed then t else t.fail .io
  | .cancel =>
    guard (s.phase == .writing)
    return { s with
      phase := if s.pending == 0 then .failed else .stopping, error := some .cancelled }
  | .cleanup =>
    guard (s.phase == .failed && s.staged > 0 && s.pending == 0)
    return { s with staged := 0 }
  | .publish =>
    guard (s.phase == .writing && s.pending == 0 && s.staged > 0)
    return { s with phase := .published, published := s.staged, staged := 0 }

def safe (limit : Limits) (s : State) : Bool :=
  s.decoded ≤ limit.decoded && s.staged + s.pending ≤ limit.stored &&
  (s.pending == 0 || ((s.phase == .writing || s.phase == .stopping) &&
    s.sample.known && fits limit s.staged s.pending s.sample && available limit s.pending s.sample)) &&
  (s.phase != .stopping || (s.pending > 0 && s.error == some .cancelled)) &&
  (s.phase != .published || (s.staged == 0 && s.pending == 0 && s.published ≤ limit.stored)) &&
  ((s.published != 0) == (s.phase == .published))

end HoiminOracle.ReportStaging
