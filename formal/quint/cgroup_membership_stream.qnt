module CgroupMembershipStream {
  type Input = Chunk(List[int]) | Interrupted | Failure
  type Token = Empty | Plus | Decimal(int) | Invalid
  type Decision = Pending | Present | Absent | Malformed | Unreadable
  type Parser = { token: Token, found: bool }
  type State = { started: bool, script: List[Input], cursor: int, parser: Parser, decision: Decision }
  var s: State

  pure val wanted = 41
  pure val whitespace = Set(9, 10, 12, 13, 32)
  pure val maxPid = 4294967295
  pure val empty = { token: Empty, found: false }
  pure val validSplit = [Chunk([43]), Chunk([48, 52]), Chunk([49, 13]), Chunk([10]), Chunk([52, 50])]
  pure val badSuffix = [Chunk([52, 49, 10]), Chunk([255])]
  pure val overflow = [Chunk([52, 49, 10, 52, 50, 57, 52, 57]), Chunk([54, 55, 50, 57, 54])]
  pure val failedRead = [Chunk([52, 49, 10]), Chunk([255]), Interrupted, Failure]
  pure val atEnd = [Chunk([52]), Chunk([49])]
  pure val absent = [Interrupted, Chunk([52, 50, 10, 43, 52, 50])]
  pure val signOnly = [Chunk([52, 49, 10, 43])]

  pure def closeToken(p: Parser): Parser = match p.token {
    | Empty => p
    | Plus => { ...p, token: Invalid }
    | Decimal(pid) => { token: Empty, found: p.found or pid == wanted }
    | Invalid => p
  }

  pure def addDigit(prefix: int, digit: int): Token = {
    val value = prefix * 10 + digit
    if (value <= maxPid) Decimal(value) else Invalid
  }

  pure def feed(p: Parser, byte: int): Parser =
    if (whitespace.contains(byte)) closeToken(p)
    else {
      val digit = byte >= 48 and byte <= 57
      val token = match p.token {
        | Empty => if (byte == 43) Plus else if (digit) addDigit(0, byte - 48) else Invalid
        | Plus => if (digit) addDigit(0, byte - 48) else Invalid
        | Decimal(prefix) => if (digit) addDigit(prefix, byte - 48) else Invalid
        | Invalid => Invalid
      }
      { ...p, token: token }
    }

  pure def finish(p: Parser): Decision = {
    val final = closeToken(p)
    if (final.token == Invalid) Malformed else if (final.found) Present else Absent
  }

  action init = s' = { started: false, script: [], cursor: 0, parser: empty, decision: Pending }
  action prepare(script: List[Input]): bool = all {
    not(s.started),
    s' = { ...s, started: true, script: script },
  }
  action advance(early: bool): bool = all {
    s.started and s.decision == Pending,
    s' = if (early and s.parser.found) { ...s, decision: Present }
      else if (s.cursor == s.script.length()) { ...s, decision: finish(s.parser) }
      else {
        val advanced = { ...s, cursor: s.cursor + 1 }
        match s.script.nth(s.cursor) {
          | Chunk(bytes) => { ...advanced, parser: bytes.foldl(s.parser, feed) }
          | Interrupted => advanced
          | Failure => { ...advanced, decision: Unreadable }
        }
      },
  }

  action scenario(script: List[Input], early: bool): bool =
    if (not(s.started)) prepare(script)
    else if (s.decision != Pending) s' = s
    else advance(early)

  action splitStep = scenario(validSplit, false)
  action badSuffixStep = scenario(badSuffix, false)
  action overflowStep = scenario(overflow, false)
  action readFailureStep = scenario(failedRead, false)
  action eofStep = scenario(atEnd, false)
  action absentStep = scenario(absent, false)
  action signOnlyStep = scenario(signOnly, false)
  action earlyStep = scenario(badSuffix, true)

  action step = any {
    all {
      nondet script = Set(validSplit, badSuffix, overflow, failedRead, atEnd, absent, signOnly).oneOf()
      prepare(script),
    },
    advance(false),
  }

  val Safety = all {
    s.parser.token == Invalid implies s.decision != Present,
    s.decision == Present or s.decision == Absent or s.decision == Malformed implies
      s.cursor == s.script.length() and s.decision == finish(s.parser),
  }
}
