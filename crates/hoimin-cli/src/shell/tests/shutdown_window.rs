//! Compare event and finalization budgets with Lean at ordinary instants
//! and near the platform's last representable whole-second tick.
use std::collections::BTreeSet;
use std::time::Duration;

use serde::Deserialize;
use tokio::time::Instant;

use super::{
    DiskStopRequested, EffectFailed, EffectId, RunControl, RunEvent, ShutdownBudget, ShutdownCause,
    StartRequested, ensure_outer_finalization_budget, establish_shutdown_budget,
    last_representable_instant,
};

#[derive(Debug, Deserialize, Copy, Clone, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
enum Event {
    Deadline,
    Cancel,
    Disk,
    Failure,
    Finish,
    Abort,
    Measurement,
    Other,
}

#[derive(Debug, Deserialize, Copy, Clone)]
#[serde(rename_all = "snake_case")]
enum Cause {
    Timeout,
    Cancellation,
    Failure,
}

#[derive(Debug, Deserialize, Copy, Clone)]
#[serde(deny_unknown_fields)]
struct Expected {
    cause: Cause,
    due: u64,
}

impl Expected {
    fn at(self, origin: Instant) -> ShutdownBudget {
        ShutdownBudget {
            cause: match self.cause {
                Cause::Timeout => ShutdownCause::TotalTimeout,
                Cause::Cancellation => ShutdownCause::Cancellation,
                Cause::Failure => ShutdownCause::Failure,
            },
            deadline: origin + Duration::from_secs(self.due),
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    event: Event,
    deadline: u64,
    observed: u64,
    request: Option<u64>,
    grace: u64,
    ordinary: Option<Expected>,
    edge: Option<Expected>,
}

impl Case {
    fn apply(
        &self,
        control: &RunControl,
        origin: Instant,
        active: &mut Option<ShutdownBudget>,
    ) -> Option<ShutdownBudget> {
        let deadline = origin + Duration::from_secs(self.deadline);
        let observed = origin + Duration::from_secs(self.observed);
        let grace = Duration::from_secs(self.grace);
        let event = match self.event {
            Event::Deadline => RunEvent::DeadlineReached,
            Event::Cancel => RunEvent::CancellationRequested,
            Event::Disk => RunEvent::DiskStopRequested(DiskStopRequested {
                failure: hoimin_core::DiskFailure {
                    reason: hoimin_core::DiskFailureReason::MeasurementFailed("sample".into()),
                    secondary: Vec::new(),
                },
            }),
            Event::Failure => RunEvent::EffectFailed(EffectFailed::other(
                EffectId(1),
                "controlled.failure",
                "failed operation",
            )),
            Event::Other => RunEvent::StartRequested(StartRequested),
            Event::Finish | Event::Abort => {
                return Some(ensure_outer_finalization_budget(
                    active,
                    self.event == Event::Abort,
                    deadline,
                    observed,
                    grace,
                ));
            }
            Event::Measurement => {
                let cleanup = active.unwrap_or_else(|| {
                    ShutdownBudget::for_total_timeout_with_grace(deadline, grace)
                });
                let failure = ShutdownBudget::after_observation_with_grace(
                    ShutdownCause::Failure,
                    observed,
                    grace,
                );
                return Some(establish_shutdown_budget(
                    active,
                    failure.bounded_by(cleanup),
                ));
            }
        };
        control.establish_event_shutdown_budget(active, &event, deadline, observed, grace)
    }

    fn replay(&self, control: &RunControl, origin: Instant, expected: Option<Expected>) {
        // Supply the time of the first request independently of when
        // the event reached the dispatch loop.
        *control.cancelled_at.lock().unwrap() =
            self.request.map(|t| origin + Duration::from_secs(t));
        let candidate = expected.map(|b| b.at(origin));
        for prior in [
            None,
            Some(Expected {
                cause: Cause::Timeout,
                due: 10,
            }),
            Some(Expected {
                cause: Cause::Cancellation,
                due: 6,
            }),
            Some(Expected {
                cause: Cause::Failure,
                due: 2,
            }),
        ] {
            let initial = prior.map(|b| b.at(origin));
            let mut active = initial;
            let reply = self.apply(control, origin, &mut active);
            // Unrelated events have no reply, even with an active budget.
            assert_eq!(
                reply,
                candidate.map(|b| initial.unwrap_or(b)),
                "{self:?} {prior:?}"
            );
            assert_eq!(active, initial.or(candidate), "{self:?} {prior:?}");
        }
    }
}

#[test]
fn shutdown_windows_match_lean_at_the_instant_limit() {
    let now = Instant::now();
    let end = last_representable_instant(now);
    assert!(end.checked_add(Duration::from_secs(1)).is_none());
    let near_end = end - Duration::from_secs(10);
    let control = RunControl::new();
    let mut seen = BTreeSet::new();
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/shutdown-window.jsonl").lines()
    {
        let c: Case = serde_json::from_str(line).unwrap();
        assert_eq!(c.schema, 1);
        assert!(seen.insert((c.event, c.deadline, c.observed, c.request, c.grace)));
        c.replay(&control, now, c.ordinary);
        c.replay(&control, near_end, c.edge);
    }
    assert_eq!(seen.len(), 186);
}
