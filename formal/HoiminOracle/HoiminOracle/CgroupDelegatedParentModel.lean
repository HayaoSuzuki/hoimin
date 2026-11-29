namespace HoiminOracle.CgroupDelegatedParent

inductive Relation | current | directParent | distantAncestor | unrelated
  deriving DecidableEq

inductive Choice | current | delegatedParent | rejected
  deriving DecidableEq

def choose (membershipVerified inMount : Bool) (configured : Option Relation) : Choice :=
  if !membershipVerified then .rejected
  else match configured with
    | none => .current
    | some .directParent => if inMount then .delegatedParent else .rejected
    | some _ => .rejected

theorem no_fallback_from_invalid_explicit_parent (inMount : Bool) (relation : Relation)
    (invalid : relation ≠ .directParent) : choose true inMount (some relation) = .rejected := by
  cases relation <;> simp_all [choose]

theorem delegated_parent_requires_verified_membership (verified inMount : Bool) (configured : Option Relation)
    (selected : choose verified inMount configured = .delegatedParent) :
    verified = true ∧ inMount = true ∧ configured = some .directParent := by
  revert selected
  cases verified <;> cases inMount <;> cases configured with
  | none => decide
  | some relation => cases relation <;> decide

theorem absent_configuration_uses_the_verified_current_group (inMount : Bool) :
    choose true inMount none = .current := rfl

end HoiminOracle.CgroupDelegatedParent
