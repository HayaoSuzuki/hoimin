namespace HoiminOracle.ReduceOutputDirectory

inductive Entry
  | absent | owned | foreign
  deriving DecidableEq

inductive Stop
  | deadline | interrupt
  deriving DecidableEq

structure Publication where
  entry : Entry
  created : Bool
  authority : Entry
  deriving DecidableEq

def publish (ready : Bool) (stopped : Option Stop) (destination : Entry) : Publication :=
  if ready = true ∧ stopped = none ∧ destination = .absent then ⟨.owned, true, .owned⟩
  else ⟨destination, false, .absent⟩

def replace (publication : Publication) (entry : Entry) : Publication :=
  { publication with entry }

def writeTarget (publication : Publication) : Entry := publication.authority

theorem stop_prevents_publication (ready : Bool) (stop : Stop) (destination : Entry) :
    publish ready (some stop) destination = ⟨destination, false, .absent⟩ := by
  simp [publish]

theorem collision_preserves_destination (ready : Bool) (stop : Option Stop)
    (destination : Entry) (occupied : destination ≠ .absent) :
    publish ready stop destination = ⟨destination, false, .absent⟩ := by
  simp [publish, occupied]

theorem publication_requires_readiness_and_empty_destination
    (ready : Bool) (stop : Option Stop) (entry : Entry) :
    (publish ready stop entry).created = true ↔
      ready = true ∧ stop = none ∧ entry = .absent := by
  cases ready <;> cases stop <;> cases entry <;> simp [publish] <;> decide

theorem replacement_does_not_redirect_writes (publication : Publication) (entry : Entry) :
    writeTarget (replace publication entry) = writeTarget publication := rfl

theorem publish_grants_only_owned_authority (ready : Bool) (stop : Option Stop)
    (entry : Entry) :
    writeTarget (publish ready stop entry) ≠ .foreign := by
  cases ready <;> cases stop <;> cases entry <;> simp [publish, writeTarget]

private def reopenTarget (publication : Publication) : Entry := publication.entry

example :
    let displaced := replace (publish true none .absent) .foreign
    reopenTarget displaced ≠ writeTarget displaced := by decide

end HoiminOracle.ReduceOutputDirectory
