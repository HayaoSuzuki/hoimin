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
  · simp only [legacyMembers, exactArity, beq_self_eq_true, if_true]
  · rfl

end HoiminOracle.ReportPayloadShape
