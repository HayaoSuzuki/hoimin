namespace HoiminOracle.ReportPayloadShape

inductive RecordEncoding (Key Value : Type)
  | named (items : List (Key × Value))
  | positional (items : List Value)

def namedMembers : RecordEncoding Key Value → Option (List (Key × Value))
  | .named items => some items
  | .positional _ => none

def legacyMembers (fieldOrder : List Key) : RecordEncoding Key Value → Option (List (Key × Value))
  | .named items => some items
  | .positional items =>
    if fieldOrder.length == items.length then some (fieldOrder.zip items) else none

theorem decoded_fields_come_from_a_named_object
    (wire : RecordEncoding Key Value) (items : List (Key × Value)) :
    namedMembers wire = some items ↔ wire = .named items := by
  cases wire <;> simp [namedMembers]

theorem object_only_decoding_preserves_named_members
    (fieldOrder : List Key) (items : List (Key × Value)) :
    namedMembers (.named items) = legacyMembers fieldOrder (.named items) := rfl

theorem exact_arity_does_not_admit_a_positional_alias
    (fieldOrder : List Key) (items : List Value) (exactArity : fieldOrder.length = items.length) :
    legacyMembers fieldOrder (.positional items) = some (fieldOrder.zip items) ∧
      namedMembers (.positional items : RecordEncoding Key Value) = none := by
  constructor
  · simp only [legacyMembers, exactArity, beq_self_eq_true, ite_true]
  · rfl

inductive VariantEncoding (Tag Value : Type)
  | name (tag : Tag)
  | nullObject (tag : Tag)
  | tagged (tag : Tag) (value : Value)

def variantAccepted [DecidableEq Tag] (names payloadTags : List Tag) :
    VariantEncoding Tag Value → Bool
  | .name tag => names.contains tag
  | .nullObject _ => false
  | .tagged tag _ => payloadTags.contains tag

def legacyVariantAccepted [DecidableEq Tag] (names payloadTags : List Tag) :
    VariantEncoding Tag Value → Bool
  | .nullObject tag => names.contains tag
  | encoding => variantAccepted names payloadTags encoding

theorem unit_variant_admission_requires_its_name [DecidableEq Tag]
    (names payloadTags : List Tag) (tag : Tag) (validName : names.contains tag = true) :
    variantAccepted names payloadTags (.name tag : VariantEncoding Tag Value) = true ∧
      variantAccepted names payloadTags (.nullObject tag : VariantEncoding Tag Value) = false := by
  exact ⟨validName, rfl⟩

theorem tagged_payload_admission_depends_on_the_payload_tag [DecidableEq Tag]
    (names payloadTags : List Tag) (tag : Tag) (payload : Value) :
    variantAccepted names payloadTags (.tagged tag payload) = true ↔ tag ∈ payloadTags := by
  simp [variantAccepted]

end HoiminOracle.ReportPayloadShape
