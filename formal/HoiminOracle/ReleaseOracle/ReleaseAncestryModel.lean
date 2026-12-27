namespace ReleaseOracle.ReleaseAncestry

inductive Reaches (edge : Nat → Nat → Prop) : Nat → Nat → Prop where
  | same (commit : Nat) : Reaches edge commit commit
  | step {child parent ancestor : Nat} :
      edge child parent → Reaches edge parent ancestor → Reaches edge child ancestor

def visible (edge : Nat → Nat → Prop) (cut : Nat → Prop) (child parent : Nat) : Prop :=
  edge child parent ∧ ¬ cut child

theorem cut_has_no_visible_parents {edge : Nat → Nat → Prop} {cut : Nat → Prop}
    {commit : Nat} (boundary : cut commit) (parent : Nat) : ¬ visible edge cut commit parent :=
  fun link => link.2 boundary

theorem visible_path_proves_full_ancestry {edge : Nat → Nat → Prop} {cut : Nat → Prop}
    {candidate released : Nat} (found : Reaches (visible edge cut) candidate released) :
    Reaches edge candidate released := by
  induction found with
  | same commit => exact .same commit
  | step link _ rest => exact .step link.1 rest

theorem full_path_is_visible_when_no_cut_is_reachable
    {edge : Nat → Nat → Prop} {cut : Nat → Prop} {candidate released : Nat}
    (full : Reaches edge candidate released)
    (complete : ∀ commit, Reaches (visible edge cut) candidate commit → ¬ cut commit) :
    Reaches (visible edge cut) candidate released := by
  induction full with
  | same commit => exact .same commit
  | @step child parent ancestor link _ rest =>
    have first : visible edge cut child parent := ⟨link, complete child (.same child)⟩
    exact .step first (rest fun node path => complete node (.step first path))

theorem negative_on_complete_candidate_history_proves_non_ancestry
    {edge : Nat → Nat → Prop} {cut : Nat → Prop} {candidate released : Nat}
    (missing : ¬ Reaches (visible edge cut) candidate released)
    (complete : ∀ commit, Reaches (visible edge cut) candidate commit → ¬ cut commit) :
    ¬ Reaches edge candidate released :=
  fun full => missing (full_path_is_visible_when_no_cut_is_reachable full complete)

/-- The fixture graph has at most five vertices along any path. Its numeric
    identifiers encode the parent edges, including the merge of commits 2 and 3. -/
def parents : Nat → List Nat
  | 1 => [0]
  | 2 => [1]
  | 3 => [0]
  | 4 => [2, 3]
  | _ => []

def walk (cuts : List Nat) : Nat → Nat → List Nat
  | 0, _ => []
  | fuel + 1, commit => commit ::
    if cuts.contains commit then [] else (parents commit).flatMap (walk cuts fuel)

inductive Verdict where
  | eligible | skipped | incomplete
  deriving DecidableEq, Repr

def classify (seen cuts : List Nat) (released : Nat) : Verdict :=
  if seen.contains released then .eligible
  else if cuts.any seen.contains then .incomplete
  else .skipped

end ReleaseOracle.ReleaseAncestry
