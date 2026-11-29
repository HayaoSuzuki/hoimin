module WindowsRootJobTermination {
  type Reply = Empty | Live | QueryFailed
  type Request = { accepted: bool, reply: Reply }
  type Command = Terminate(Request) | Refresh(Reply)
  type Outcome = Initial | Quiescent | StillLive | RequestError | QueryError
  type Variant = Correct | TrustRequest | ForgetRequestOnQueryFailure
  type State = { requested: bool, attempts: int, accepted: int, queries: int,
    queried: bool, reply: Reply, outcome: Outcome, history: List[Command] }
  var s: State

  action init = s' = { requested: false, attempts: 0, accepted: 0, queries: 0,
    queried: false, reply: Empty, outcome: Initial, history: [] }

  pure def query(before: State, reply: Reply, mode: Variant): State = {
    ...before,
    requested: before.requested and not(mode == ForgetRequestOnQueryFailure and reply == QueryFailed),
    queries: before.queries + 1,
    queried: true,
    reply: reply,
    outcome: match reply {
      | Empty => Quiescent
      | Live => StillLive
      | QueryFailed => QueryError
    },
  }

  pure def execute(before: State, command: Command, mode: Variant): State =
    match command {
      | Refresh(reply) => query(before, reply, Correct)
      | Terminate(request) => if (before.requested) query(before, request.reply, mode)
        else {
          val attempted = { ...before, attempts: before.attempts + 1 }
          if (not(request.accepted)) { ...attempted, queried: false, outcome: RequestError }
          else {
            val requested = { ...attempted, requested: true, accepted: before.accepted + 1 }
            if (mode == TrustRequest) { ...requested, queried: false, outcome: Quiescent }
            else query(requested, request.reply, mode)
          }
        }
    }

  action apply(command: Command, mode: Variant): bool =
    s' = execute({ ...s, history: s.history.append(command) }, command, mode)

  action scenario(commands: List[Command], mode: Variant): bool =
    if (s.history.length() == commands.length()) s' = s
    else apply(commands.nth(s.history.length()), mode)

  pure def terminate(accepted: bool, reply: Reply): Command =
    Terminate({ accepted: accepted, reply: reply })

  action failedRequestRetryStep = scenario([terminate(false, Empty), terminate(true, Live),
    terminate(false, Empty)], Correct)
  action failedQueryRetryStep = scenario([terminate(true, QueryFailed), terminate(false, Empty)], Correct)
  action freshCountStep = scenario([terminate(true, Empty), terminate(false, QueryFailed)], Correct)
  action refreshStep = scenario([Refresh(QueryFailed), Refresh(Live), Refresh(Empty),
    terminate(true, Live), Refresh(QueryFailed), terminate(false, Empty)], Correct)
  action prematureQuiescenceStep = scenario([terminate(true, Live)], TrustRequest)
  action forgottenRequestStep = scenario([terminate(true, QueryFailed), terminate(true, Empty)],
    ForgetRequestOnQueryFailure)

  action step = {
    nondet reply = Set(Empty, Live, QueryFailed).oneOf()
    nondet accepted = Bool.oneOf()
    nondet command = Set(Refresh(reply), terminate(accepted, reply)).oneOf()
    apply(command, Correct)
  }

  val Safety = all {
    (s.outcome == Quiescent) == (s.queried and s.reply == Empty),
    (s.outcome == StillLive) == (s.queried and s.reply == Live),
    (s.outcome == QueryError) == (s.queried and s.reply == QueryFailed),
    s.outcome == RequestError implies not(s.queried or s.requested),
    s.requested == (s.accepted == 1),
    s.accepted <= 1 and s.accepted <= s.attempts,
  }
}
