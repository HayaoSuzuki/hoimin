namespace HoiminOracle.CgroupThreadedCleanup

inductive Scan | readable | threadedDescendant | threadedRoot | unreadable
  deriving DecidableEq

inductive Population | empty | populated | unreadable
  deriving DecidableEq

inductive Outcome | complete | retry | memberError | populationError
  deriving DecidableEq

def finish (kernelKill : Bool) (scan : Scan) (population : Population) : Outcome :=
  if !kernelKill && (decide (scan = .threadedRoot) || decide (scan = .unreadable)) then
    .memberError
  else match population with
    | .empty => .complete
    | .populated => .retry
    | .unreadable => .populationError

theorem kernel_cleanup_uses_only_hierarchical_population (scan : Scan) (population : Population) :
    finish true scan population = finish true .readable population := rfl

theorem fallback_reads_processes_at_the_threaded_domain (population : Population) :
    finish false .threadedDescendant population = finish false .readable population := rfl

theorem fallback_cannot_skip_a_threaded_root (population : Population) :
    finish false .threadedRoot population = .memberError := rfl

theorem completion_requires_empty_population (kernelKill : Bool) (scan : Scan) (population : Population)
    (completed : finish kernelKill scan population = .complete) : population = .empty := by
  revert completed
  cases kernelKill <;> cases scan <;> cases population <;> decide

end HoiminOracle.CgroupThreadedCleanup
