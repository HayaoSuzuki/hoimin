module WindowsJobNotifications {
  type Packet = MemoryNotice | ProcessNotice | OtherNotice | QueueEmpty | ReadError
  type Outcome = Pending | Original | OutOfMemory | ProcessLimit | ReadFailed
  type State = { packets: List[Packet], memory: bool, processes: bool, outcome: Outcome }
  var s: State

  action init = s' = { packets: [], memory: false, processes: false, outcome: Pending }

  pure def classify(memory: bool, processes: bool): Outcome =
    if (memory) OutOfMemory else if (processes) ProcessLimit else Original

  pure def observe(current: State, packet: Packet, legacy: bool): State = {
    val received = { ...current, packets: current.packets.append(packet) }
    match packet {
      | MemoryNotice => { ...received, memory: true }
      | ProcessNotice => { ...received, processes: true }
      | OtherNotice => received
      | QueueEmpty => { ...received, outcome: classify(current.memory, current.processes) }
      | ReadError => { ...received,
          outcome: if (legacy) classify(current.memory, current.processes) else ReadFailed }
    }
  }

  action read(packet: Packet, legacy: bool): bool = all {
    s.outcome == Pending,
    s' = observe(s, packet, legacy),
  }

  action scenario(script: List[Packet], legacy: bool): bool =
    if (s.outcome == Pending and s.packets.length() < script.length())
      read(script.nth(s.packets.length()), legacy)
    else s' = s

  action emptyStep = scenario([OtherNotice, QueueEmpty], false)
  action processStep = scenario([OtherNotice, ProcessNotice, QueueEmpty], false)
  action memoryStep = scenario([MemoryNotice, ProcessNotice, QueueEmpty], false)
  action reorderedStep = scenario([ProcessNotice, MemoryNotice, ProcessNotice, QueueEmpty], false)
  action errorFirstStep = scenario([ReadError, QueueEmpty], false)
  action errorAfterProcessStep = scenario([ProcessNotice, ReadError, MemoryNotice], false)
  action errorAfterMemoryStep = scenario([MemoryNotice, ReadError], false)
  action legacyStep = scenario([ReadError], true)

  action step = {
    nondet packet = Set(MemoryNotice, ProcessNotice, OtherNotice, QueueEmpty, ReadError).oneOf()
    read(packet, false)
  }

  pure def sawPacket(packets: List[Packet], packet: Packet): bool =
    packets.foldl(false, (found, entry) => found or entry == packet)

  val Safety = all {
    s.memory == sawPacket(s.packets, MemoryNotice),
    s.processes == sawPacket(s.packets, ProcessNotice),
    s.outcome == if (sawPacket(s.packets, ReadError)) ReadFailed
      else if (sawPacket(s.packets, QueueEmpty)) classify(s.memory, s.processes) else Pending,
    s.packets.length() > 0 implies {
      val prior = s.packets.slice(0, s.packets.length() - 1)
      not(sawPacket(prior, ReadError) or sawPacket(prior, QueueEmpty))
    },
  }
}
