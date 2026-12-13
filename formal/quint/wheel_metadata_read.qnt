module WheelMetadataRead {
  type Record = Field(int) | Continuation | Envelope | Blank | Description
  type Phase = Prepare | Reading | Accepted | CrcError | InvalidUtf8
  type State = { phase: Phase, records: List[Record], consumed: int, headers: List[Record],
    inBody: bool, encodingValid: bool, crcChecked: bool, crcValid: bool }

  var s: State

  pure def headerRecord(record: Record): bool = not(record.in(Set(Blank, Description)))

  pure def headerPrefix(records: List[Record]): List[Record] =
    records.foldl({ body: false, headers: [] }, (partial, record) =>
      if (partial.body) partial
      else if (headerRecord(record)) { ...partial, headers: partial.headers.append(record) }
      else { ...partial, body: true }).headers

  action init = s' = { phase: Prepare, records: [], consumed: 0, headers: [],
    inBody: false, encodingValid: true, crcChecked: false, crcValid: false }

  action openMetadata(records: List[Record]): bool = all {
    s.phase == Prepare,
    s' = { ...s, records: records, phase: Reading },
  }

  action readRecord(valid: bool, retainBody: bool): bool = all {
    s.phase == Reading,
    s.consumed < s.records.length(),
    val record = s.records[s.consumed]
    val body = s.inBody or not(headerRecord(record))
    val retain = s.encodingValid and valid and (not(body) or retainBody)
    s' = { ...s, consumed: s.consumed + 1, encodingValid: s.encodingValid and valid,
      inBody: body, headers: if (retain) s.headers.append(record) else s.headers },
  }

  action finish(validCrc: bool, crcFirst: bool): bool = all {
    s.phase == Reading,
    s.consumed == s.records.length(),
    s' = { ...s, crcChecked: true, crcValid: validCrc,
      phase: if (not(crcFirst) and not(s.encodingValid)) InvalidUtf8
        else if (not(validCrc)) CrcError else if (not(s.encodingValid)) InvalidUtf8 else Accepted },
  }

  action stopsAtBodyStep = all {
    s.phase == Reading and s.inBody,
    s' = { ...s, phase: Accepted },
  }

  action stopped = all { s.phase.in(Set(Accepted, CrcError, InvalidUtf8)), s' = s }

  action step = any {
    {
      nondet records = Set([], [Field(1)], [Field(1), Blank, Description, Field(2)],
        [Envelope, Field(1), Continuation, Description, Field(2)], [Blank, Field(1)]).oneOf()
      openMetadata(records)
    },
    readRecord(true, false), readRecord(false, false), finish(true, true), finish(false, true), stopped,
  }

  action validDescriptionWithPolicy(retainBody: bool, drain: bool): bool = match s.phase {
    | Prepare => openMetadata([Field(1), Continuation, Blank, Description, Field(2)])
    | Reading =>
        if (not(drain) and s.inBody) stopsAtBodyStep
        else if (s.consumed == s.records.length()) finish(true, true)
        else readRecord(true, retainBody)
    | _ => stopped
  }
  action validDescriptionStep = validDescriptionWithPolicy(false, true)
  action storesDescriptionStep = validDescriptionWithPolicy(true, true)
  action acceptsBeforeCheckingDescriptionStep = validDescriptionWithPolicy(false, false)

  action damagedDescriptionWithPolicy(crcFirst: bool): bool = match s.phase {
    | Prepare => openMetadata([Field(1), Blank, Description])
    | Reading =>
        if (s.consumed == s.records.length()) finish(false, crcFirst)
        else readRecord(s.consumed < 2, false)
    | _ => stopped
  }
  action damagedDescriptionStep = damagedDescriptionWithPolicy(true)
  action decodesBeforeCrcStep = damagedDescriptionWithPolicy(false)

  val Safety = {
    val expected = headerPrefix(s.records.slice(0, s.consumed))
    all {
      s.consumed <= s.records.length(),
      if (s.headers.length() > expected.length()) false
        else s.headers == expected.slice(0, s.headers.length()),
      s.encodingValid implies s.headers == expected,
      if (s.phase.in(Set(Accepted, CrcError, InvalidUtf8))) all {
        s.consumed == s.records.length(), s.crcChecked,
        s.phase == (if (not(s.crcValid)) CrcError else if (not(s.encodingValid)) InvalidUtf8 else Accepted),
      } else not(s.crcChecked),
    }
  }
}
