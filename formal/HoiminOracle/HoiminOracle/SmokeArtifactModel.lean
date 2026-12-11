namespace HoiminOracle.SmokeArtifact

inductive Digest | original | replacement
  deriving DecidableEq, Repr

inductive Kind | archive | linuxArchive | wheel | abiWheel
  deriving DecidableEq, Repr

inductive Use | extract | elf | metadata | auditwheel | uvx | pip | execute | report
  deriving DecidableEq, Repr

inductive Receipt | standalone | validated (digest : Digest) | invalidManifest | missingAsset
  deriving DecidableEq, Repr

def pipeline : Kind → List Use
  | .archive => [.extract, .execute, .report]
  | .linuxArchive => [.extract, .elf, .execute, .report]
  | .wheel => [.metadata, .uvx, .pip, .execute, .report]
  | .abiWheel => [.metadata, .auditwheel, .uvx, .pip, .execute, .report]

def authorize (receipt : Receipt) (captured : Option Digest) : Option Digest :=
  match receipt with
  | .standalone => captured
  | .validated expected => if captured = some expected then captured else none
  | .invalidManifest | .missingAsset => none

theorem release_authorization_requires_the_approved_digest (expected observed : Digest)
    (captured : Option Digest) (authorized : authorize (.validated expected) captured = some observed) :
    captured = some expected ∧ observed = expected := by
  by_cases equal : captured = some expected <;> simp_all [authorize]

abbrev Edit := Use × Option Digest
abbrev Trace := List (Use × Option Digest)

def preservedTrace (kind : Kind) (captured : Digest) : Trace :=
  (pipeline kind).map (·, some captured)

theorem every_use_reads_the_captured_digest
    (kind : Kind) (captured : Digest) (use : Use) (observed : Option Digest)
    (consumed : (use, observed) ∈ preservedTrace kind captured) :
    observed = some captured := by
  obtain ⟨_, _, equality⟩ := List.mem_map.mp consumed
  exact (congrArg Prod.snd equality).symm

private def readsMutableFile (source installed : Option Digest) (edits : List Edit) :
    List Use → Trace
  | [] => []
  | use :: rest =>
    let source := ((edits.find? (fun edit => edit.1 == use)).map Prod.snd).getD source
    let observed := if use == .execute || use == .elf then installed else source
    let installed := if use == .extract || use == .pip then observed else installed
    (use, observed) :: readsMutableFile source installed edits rest

def evaluate (kind : Kind) (receipt : Receipt) (source : Option Digest) (edits : List Edit)
    (preserve := true) : Option Trace :=
  (authorize receipt source).map fun captured =>
    if preserve then preservedTrace kind captured
    else readsMutableFile source none edits (pipeline kind)

theorem successful_smoke_verification_and_reporting_use_the_approved_bytes
    (kind : Kind) (expected : Digest) (source : Option Digest) (edits : List Edit)
    (trace : Trace) (success : evaluate kind (.validated expected) source edits = some trace) :
    source = some expected ∧ trace = preservedTrace kind expected := by
  by_cases equal : source = some expected <;> simp_all [evaluate, authorize]

end HoiminOracle.SmokeArtifact
