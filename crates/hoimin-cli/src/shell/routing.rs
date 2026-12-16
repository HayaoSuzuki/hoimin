//! The Lean effect routing audit checks this exhaustive table.
use super::{Dispatch, RunEffect, SerialEffect};

pub(super) fn is_disk_guarded_dispatch(effect: &RunEffect) -> bool {
    matches!(
        effect,
        RunEffect::AnalyzeFile(_) | RunEffect::RunBaseline(_) | RunEffect::RunMutant(_)
    )
}

pub(super) fn route(effect: RunEffect) -> Dispatch {
    match effect {
        RunEffect::RunBaseline(v) => Dispatch::Baseline(v),
        RunEffect::RunMutant(v) => Dispatch::Mutant(v),
        RunEffect::ObserveRemainingBudget(v) => Dispatch::Budget(v),
        RunEffect::Preflight(_)
        | RunEffect::CreateWorker(_)
        | RunEffect::ReadCandidate(_)
        | RunEffect::ApplyMutation(_)
        | RunEffect::ResetWorker(_)
        | RunEffect::VerifyOriginals(_)
        | RunEffect::Cleanup(_) => Dispatch::Blocking(effect),
        RunEffect::AnalyzeFile(v) => Dispatch::Serial(SerialEffect::AnalyzeFile(v)),
        RunEffect::ResolveTargets(v) => Dispatch::Serial(SerialEffect::ResolveTargets(v)),
        RunEffect::LoadSession(v) => Dispatch::Serial(SerialEffect::LoadSession(v)),
        RunEffect::LookupStoredResult(v) => Dispatch::Serial(SerialEffect::LookupStoredResult(v)),
        RunEffect::BeginSession(v) => Dispatch::Serial(SerialEffect::BeginSession(v)),
        RunEffect::PersistResult(v) => Dispatch::Serial(SerialEffect::PersistResult(v)),
        RunEffect::FinishSession(v) => Dispatch::Serial(SerialEffect::FinishSession(v)),
        RunEffect::EmitOutput(v) => Dispatch::Serial(SerialEffect::EmitOutput(v)),
    }
}
