namespace HoiminOracle.CgroupTerminalCounters

structure Counters where
  oomKills : Nat
  deniedForks : Nat
  deriving DecidableEq

def unique : List Nat → Option Nat
  | [value] => some value
  | _ => none

def snapshot (oomKills deniedForks : List Nat) : Option Counters := do
  return ⟨← unique oomKills, ← unique deniedForks⟩

def update (previous : Counters) (oomKills deniedForks : List Nat) : Counters :=
  (snapshot oomKills deniedForks).getD previous

theorem valid_zero_is_an_observation : snapshot [0] [0] = some ⟨0, 0⟩ := rfl

theorem absent_oom_counter_is_not_a_zero_sample (forks : List Nat) : snapshot [] forks = none := rfl

theorem duplicate_fork_counter_preserves_previous_sample (previous : Counters) (oom : List Nat)
    (first second : Nat) (tail : List Nat) :
    update previous oom (first :: second :: tail) = previous := by
  cases unique oom <;> simp [update, snapshot, unique]

end HoiminOracle.CgroupTerminalCounters
