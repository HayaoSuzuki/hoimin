namespace HoiminOracle.CgroupMemberSweep

inductive Fault where
  | unreadableGroup | deniedMember
  deriving DecidableEq

structure Work where
  group : Nat
  member : Option Nat
  fault : Option Fault
  deriving DecidableEq

structure Observation where
  admitted : List Work
  firstFault : Option Fault
  timedOut : Bool
  deriving DecidableEq

def scan : Nat → List Work → Observation
  | _, [] => ⟨[], none, false⟩
  | 0, _ :: _ => ⟨[], none, true⟩
  | budget + 1, work :: rest =>
    let continued := scan budget rest
    let error := match work.fault with
      | some fault => some fault
      | none => continued.firstFault
    ⟨work :: continued.admitted, error, continued.timedOut⟩

theorem scan_attempts_the_entire_admitted_prefix (budget : Nat) (work : List Work) :
    (scan budget work).admitted = work.take budget := by
  induction budget generalizing work with
  | zero => cases work <;> rfl
  | succ budget ih => cases work <;> simp [scan, ih]

theorem scan_times_out_when_work_remains (budget : Nat) (work : List Work) :
    (scan budget work).timedOut = decide (budget < work.length) := by
  induction budget generalizing work with
  | zero => cases work <;> simp [scan]
  | succ budget ih => cases work <;> simp [scan, ih]

theorem an_admitted_failure_is_followed_by_later_work (budget : Nat) (work : Work)
    (rest : List Work) (fault : Fault) (failed : work.fault = some fault) :
    (scan (budget + 1) (work :: rest)).admitted = work :: rest.take budget ∧
    (scan (budget + 1) (work :: rest)).firstFault = some fault := by
  simp [scan, failed, scan_attempts_the_entire_admitted_prefix]

theorem timed_out_sweep_retains_the_first_failure (group member : Nat) (nextWork : Work) :
    scan 1 [⟨group, some member, some .deniedMember⟩, nextWork] =
      ⟨[⟨group, some member, some .deniedMember⟩], some .deniedMember, true⟩ := rfl

example : (scan 2 [⟨0, none, some .unreadableGroup⟩, ⟨1, none, none⟩]).admitted.length = 2 := rfl

end HoiminOracle.CgroupMemberSweep
