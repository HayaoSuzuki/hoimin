// A slot is keyed by the destination directory and the report/asset name pair.
// The release_directory_lease model checks how each holder obtains its lease.
module SbomFinalizeRecovery {
  type Writer = A | B
  type Key = Primary | Secondary
  type Owner = Free | Held(Writer)
  type Draft = Absent | Marked | Prefix(Writer) | Approved(Writer)
  type Report = Prior | Published(Writer)
  type Claim = Idle | Active(Key)
  type Slot = { owner: Owner, draft: Draft }
  type State = { slots: Key -> Slot, claims: Writer -> Claim, report: Report }

  var s: State
  pure val writers = Set(A, B)
  pure val slotKeys = Set(Primary, Secondary)
  pure val free: Slot = { owner: Free, draft: Absent }

  action init = s' = { slots: slotKeys.mapBy(_ => free), claims: writers.mapBy(_ => Idle), report: Prior }

  def canClaim(writer: Writer, key: Key): bool =
    s.claims.get(writer) == Idle and s.slots.get(key).owner == Free

  action claim(writer: Writer, key: Key, ignoreOwner: bool): bool = all {
    s.claims.get(writer) == Idle,
    canClaim(writer, key) or ignoreOwner,
    s' = { ...s, slots: s.slots.put(key, { owner: Held(writer), draft: Marked }),
      claims: s.claims.put(writer, Active(key)) },
  }

  action write(writer: Writer, key: Key, complete: bool): bool = {
    val slot = s.slots.get(key)
    all {
      slot.owner == Held(writer) and slot.draft == Marked,
      s' = { ...s, slots: s.slots.put(key, { ...slot,
        draft: if (complete) Approved(writer) else Prefix(writer) }) },
    }
  }

  action replace(writer: Writer, key: Key): bool = {
    val slot = s.slots.get(key)
    all {
      slot.owner == Held(writer) and slot.draft == Approved(writer),
      s' = { ...s, slots: s.slots.put(key, { ...slot, draft: Marked }), report: Published(writer) },
    }
  }

  action releaseSlot(writer: Writer, key: Key, exited: bool): bool = {
    val slot = s.slots.get(key)
    all {
      slot.owner == Held(writer),
      s' = { ...s, slots: s.slots.put(key, if (exited) { ...slot, owner: Free } else free),
        claims: s.claims.put(writer, Idle) },
    }
  }

  action step = {
    nondet writer = writers.oneOf()
    nondet key = slotKeys.oneOf()
    nondet option = Bool.oneOf()
    any {
      claim(writer, key, false),
      write(writer, key, option),
      replace(writer, key),
      releaseSlot(writer, key, option),
      s' = s,
    }
  }

  action reclaimExitedDraftStep = {
    val primary = s.slots.get(Primary)
    if (primary == free and s.report == Prior) claim(A, Primary, false)
    else if (primary.owner == Held(A) and primary.draft == Marked) write(A, Primary, false)
    else if (primary.owner == Held(A)) releaseSlot(A, Primary, true)
    else if (primary.owner == Free and primary.draft == Prefix(A)) claim(B, Primary, false)
    else if (s.report == Published(B) and primary.owner == Held(B)) releaseSlot(B, Primary, false)
    else if (primary.owner == Held(B) and primary.draft == Marked) write(B, Primary, true)
    else if (primary.owner == Held(B)) replace(B, Primary)
    else s' = s
  }

  action reclaimsLiveDraftStep =
    if (s.slots.get(Primary).owner == Held(A)) claim(B, Primary, true) else claim(A, Primary, false)

  val Safety = all {
    slotKeys.forall(key => writers.forall(writer =>
      (s.slots.get(key).owner == Held(writer)) iff s.claims.get(writer) == Active(key))),
    slotKeys.forall(key => {
      val slot = s.slots.get(key)
      slot.owner != Free implies slot.draft != Absent
    }),
  }
}
