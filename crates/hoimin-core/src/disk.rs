use std::num::NonZeroU64;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const DISK_SAMPLE_INTERVAL: Duration = Duration::from_millis(250);

pub const WORKSPACE_SIZE_EXCEEDED: &str = "workspace.size.exceeded";
pub const FILESYSTEM_RESERVE_REACHED: &str = "filesystem.reserve.reached";
pub const DISK_MEASUREMENT_FAILED: &str = "disk.measurement.failed";
pub const PROCESS_LIFECYCLE_FAILED: &str = "process.failed";
pub const WORKSPACE_CLEANUP_FAILED: &str = "workspace.cleanup.failed";
pub const WORKSPACE_CLEANUP_DEFERRED: &str = "workspace.cleanup.deferred";

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct DiskPolicy {
    pub max_owned_bytes: NonZeroU64,
    pub min_free_bytes: NonZeroU64,
}

impl DiskPolicy {
    #[must_use]
    pub fn evaluate(self, observation: DiskObservation) -> DiskDecision {
        evaluate_disk_policy(self, observation)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DiskObservation {
    pub owned_bytes: u64,
    pub available_bytes: u64,
    pub measured_in: Duration,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub enum DiskDecision {
    Continue,
    Stop(DiskFailure),
}

/// A primary disk stop with required reason data and independent diagnostics.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DiskFailure {
    pub reason: DiskFailureReason,
    pub secondary: Vec<DiskSecondary>,
}

impl DiskFailure {
    /// Returns the stable diagnostic code derived from the reason.
    #[must_use]
    pub const fn code(&self) -> &'static str {
        self.reason.kind().code()
    }

    /// Select the first confirmed limit violation in a cleanup batch and retain the other evidence.
    pub fn prefer_observed_limit(&mut self) {
        if self.reason.is_capacity_observation() {
            return;
        }
        let Some(reason) = self.secondary.iter().find_map(|evidence| match evidence {
            DiskSecondary::Observation {
                reason: DiskStopReason::WorkspaceSizeExceeded,
                value,
            } => Some(DiskFailureReason::WorkspaceSizeExceeded(*value)),
            DiskSecondary::Observation {
                reason: DiskStopReason::FilesystemReserveReached,
                value,
            } => Some(DiskFailureReason::FilesystemReserveReached(*value)),
            _ => None,
        }) else {
            return;
        };
        let observed = reason.to_secondary();
        let previous = std::mem::replace(&mut self.reason, reason).to_secondary();
        self.secondary
            .retain(|evidence| evidence != &observed && evidence != &previous);
        self.secondary.insert(0, previous);
    }
}

/// Required evidence for each primary stop. Codes derive from the variant.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum DiskFailureReason {
    /// The owned workspace reaches its configured size limit.
    WorkspaceSizeExceeded(DiskObservation),
    /// The filesystem reaches its configured free-space reserve.
    FilesystemReserveReached(DiskObservation),
    /// A planned owned write would reach the limit before any bytes are written.
    OwnedAdmissionRefused(String),
    /// A planned write would reach the free-space reserve before any bytes are written.
    FilesystemAdmissionRefused(String),
    /// Disk measurement fails with the supplied explanation.
    MeasurementFailed(String),
    /// Process drain fails with the supplied explanation.
    ProcessFailed(String),
}

impl DiskFailureReason {
    #[must_use]
    pub const fn is_capacity_observation(&self) -> bool {
        matches!(
            self,
            Self::WorkspaceSizeExceeded(_) | Self::FilesystemReserveReached(_)
        )
    }

    /// Returns the payload-free label used by secondary evidence and oracles.
    #[must_use]
    pub const fn kind(&self) -> DiskStopReason {
        match self {
            Self::WorkspaceSizeExceeded(_) | Self::OwnedAdmissionRefused(_) => {
                DiskStopReason::WorkspaceSizeExceeded
            }
            Self::FilesystemReserveReached(_) | Self::FilesystemAdmissionRefused(_) => {
                DiskStopReason::FilesystemReserveReached
            }
            Self::MeasurementFailed(_) => DiskStopReason::MeasurementFailed,
            Self::ProcessFailed(_) => DiskStopReason::ProcessFailed,
        }
    }

    /// Projects the complete primary evidence without dropping measurement duration.
    #[must_use]
    pub fn to_secondary(&self) -> DiskSecondary {
        match self {
            Self::WorkspaceSizeExceeded(value) | Self::FilesystemReserveReached(value) => {
                DiskSecondary::Observation {
                    reason: self.kind(),
                    value: *value,
                }
            }
            Self::MeasurementFailed(message)
            | Self::ProcessFailed(message)
            | Self::OwnedAdmissionRefused(message)
            | Self::FilesystemAdmissionRefused(message) => DiskSecondary::Error {
                code: self.kind().code().into(),
                message: message.clone(),
            },
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiskStopReason {
    WorkspaceSizeExceeded,
    FilesystemReserveReached,
    MeasurementFailed,
    ProcessFailed,
}

impl DiskStopReason {
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            Self::WorkspaceSizeExceeded => WORKSPACE_SIZE_EXCEEDED,
            Self::FilesystemReserveReached => FILESYSTEM_RESERVE_REACHED,
            Self::MeasurementFailed => DISK_MEASUREMENT_FAILED,
            Self::ProcessFailed => PROCESS_LIFECYCLE_FAILED,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum DiskSecondary {
    Observation {
        reason: DiskStopReason,
        value: DiskObservation,
    },
    Error {
        code: String,
        message: String,
    },
}

impl DiskSecondary {
    #[must_use]
    pub fn code(&self) -> &str {
        match self {
            Self::Observation { reason, .. } => reason.code(),
            Self::Error { code, .. } => code,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiskRootId {
    Execution,
    Delivery,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum DiskCleanupOutcome {
    Clean,
    Failed(String),
    Deferred(String),
    Retained,
}

/// One root's cleanup observation. Deferred records an outcome but blocks finish.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum DiskCleanupState {
    NotRequested,
    Requested,
    Completed(DiskCleanupOutcome),
}

/// An owned root and its single cleanup state, kept in registration order.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DiskRootEntry {
    pub root: DiskRootId,
    pub cleanup: DiskCleanupState,
}

#[derive(Clone, Copy, Debug, Eq, Error, PartialEq)]
pub enum DiskLifecycleError {
    #[error("duplicate disk root {0:?}")]
    DuplicateRoot(DiskRootId),
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum DiskLifecycleEvent {
    DispatchRequested,
    Observation {
        policy: DiskPolicy,
        value: DiskObservation,
    },
    MeasurementFailed {
        message: String,
    },
    ProcessDrainSucceeded,
    ProcessDrainFailed,
    OutputDrainSucceeded,
    OutputDrainFailed,
    MonitorJoinSucceeded,
    MonitorJoinFailed,
    ReportSucceeded,
    ReportFailed,
    CleanupRequested {
        root: DiskRootId,
    },
    CleanupCompleted {
        root: DiskRootId,
        outcome: DiskCleanupOutcome,
    },
    FinishRequested,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiskComponentState {
    Pending,
    Succeeded,
    Failed,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DiskLifecycleSnapshot {
    pub stop: Option<DiskFailure>,
    pub secondary: Vec<DiskSecondary>,
    pub active: u64,
    pub dispatched: u64,
    /// Owned roots and cleanup observations in their original registration order.
    pub roots: Vec<DiskRootEntry>,
    pub process_drain: DiskComponentState,
    pub output_drain: DiskComponentState,
    pub monitor_join: DiskComponentState,
    pub report: DiskComponentState,
    pub finished: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DiskLifecycle {
    stop: Option<DiskFailure>,
    secondary: Vec<DiskSecondary>,
    active: u64,
    dispatched: u64,
    roots: Vec<DiskRootEntry>,
    process_drain: DiskComponentState,
    output_drain: DiskComponentState,
    monitor_join: DiskComponentState,
    report: DiskComponentState,
    finished: bool,
}

impl DiskLifecycle {
    /// Creates a lifecycle with the complete finite set of owned roots.
    ///
    /// # Errors
    ///
    /// Returns [`DiskLifecycleError::DuplicateRoot`] when a logical root is listed twice.
    pub fn new(
        owned_roots: impl IntoIterator<Item = DiskRootId>,
    ) -> Result<Self, DiskLifecycleError> {
        let mut roots: Vec<DiskRootEntry> = Vec::new();
        for root in owned_roots {
            if roots.iter().any(|entry| entry.root == root) {
                return Err(DiskLifecycleError::DuplicateRoot(root));
            }
            roots.push(DiskRootEntry {
                root,
                cleanup: DiskCleanupState::NotRequested,
            });
        }
        Ok(Self {
            stop: None,
            secondary: Vec::new(),
            active: 0,
            dispatched: 0,
            roots,
            process_drain: DiskComponentState::Pending,
            output_drain: DiskComponentState::Pending,
            monitor_join: DiskComponentState::Pending,
            report: DiskComponentState::Pending,
            finished: false,
        })
    }

    pub fn apply(&mut self, event: DiskLifecycleEvent) -> bool {
        apply_disk_lifecycle_event(self, event)
    }

    /// Whether process/output drain and monitor join all succeeded.
    /// This does not establish quiescence of a caller-owned measurement task.
    /// Unlike a snapshot, this query does not clone root or diagnostic evidence.
    #[must_use]
    pub fn safety_succeeded(&self) -> bool {
        all_safety_succeeded(self)
    }

    #[must_use]
    pub fn may_finish(&self) -> bool {
        self.active == 0
            && settled(self.process_drain)
            && settled(self.output_drain)
            && settled(self.monitor_join)
            && self.report == DiskComponentState::Succeeded
            && self.roots.iter().all(|entry| {
                matches!(
                    entry.cleanup,
                    DiskCleanupState::Completed(DiskCleanupOutcome::Clean)
                ) || (entry.root != DiskRootId::Delivery
                    && matches!(
                        entry.cleanup,
                        DiskCleanupState::Completed(
                            DiskCleanupOutcome::Failed(_) | DiskCleanupOutcome::Retained
                        )
                    ))
            })
    }

    #[must_use]
    pub fn snapshot(&self) -> DiskLifecycleSnapshot {
        let mut stop = self.stop.clone();
        if let Some(failure) = &mut stop {
            failure.secondary.clone_from(&self.secondary);
        }
        DiskLifecycleSnapshot {
            stop,
            secondary: self.secondary.clone(),
            active: self.active,
            dispatched: self.dispatched,
            roots: self.roots.clone(),
            process_drain: self.process_drain,
            output_drain: self.output_drain,
            monitor_join: self.monitor_join,
            report: self.report,
            finished: self.finished,
        }
    }
}

#[must_use]
pub fn evaluate_disk_policy(policy: DiskPolicy, observation: DiskObservation) -> DiskDecision {
    let reserve = observation.available_bytes <= policy.min_free_bytes.get();
    let size = observation.owned_bytes >= policy.max_owned_bytes.get();
    if !reserve && !size {
        return DiskDecision::Continue;
    }
    let secondary = if reserve && size {
        vec![DiskSecondary::Observation {
            reason: DiskStopReason::WorkspaceSizeExceeded,
            value: observation,
        }]
    } else {
        Vec::new()
    };
    DiskDecision::Stop(DiskFailure {
        reason: if reserve {
            DiskFailureReason::FilesystemReserveReached(observation)
        } else {
            DiskFailureReason::WorkspaceSizeExceeded(observation)
        },
        secondary,
    })
}

pub fn apply_disk_lifecycle_event(
    lifecycle: &mut DiskLifecycle,
    event: DiskLifecycleEvent,
) -> bool {
    if lifecycle.finished {
        return false;
    }
    match event {
        DiskLifecycleEvent::DispatchRequested => {
            if lifecycle.stop.is_some() || lifecycle.process_drain != DiskComponentState::Pending {
                return false;
            }
            let Some(active) = lifecycle.active.checked_add(1) else {
                return false;
            };
            let Some(dispatched) = lifecycle.dispatched.checked_add(1) else {
                return false;
            };
            lifecycle.active = active;
            lifecycle.dispatched = dispatched;
        }
        DiskLifecycleEvent::Observation { policy, value } => {
            if let DiskDecision::Stop(failure) = evaluate_disk_policy(policy, value) {
                record_failure(lifecycle, failure);
            }
        }
        DiskLifecycleEvent::MeasurementFailed { message } => {
            record_failure(
                lifecycle,
                DiskFailure {
                    reason: DiskFailureReason::MeasurementFailed(message),
                    secondary: Vec::new(),
                },
            );
        }
        DiskLifecycleEvent::ProcessDrainSucceeded => {
            return complete_process_drain(lifecycle, DiskComponentState::Succeeded);
        }
        DiskLifecycleEvent::ProcessDrainFailed => {
            if !complete_process_drain(lifecycle, DiskComponentState::Failed) {
                return false;
            }
            record_failure(
                lifecycle,
                DiskFailure {
                    reason: DiskFailureReason::ProcessFailed("process drain failed".to_owned()),
                    secondary: Vec::new(),
                },
            );
            return true;
        }
        DiskLifecycleEvent::OutputDrainSucceeded => {
            return complete_component(&mut lifecycle.output_drain, DiskComponentState::Succeeded);
        }
        DiskLifecycleEvent::OutputDrainFailed => {
            return complete_component(&mut lifecycle.output_drain, DiskComponentState::Failed);
        }
        DiskLifecycleEvent::MonitorJoinSucceeded => {
            return complete_component(&mut lifecycle.monitor_join, DiskComponentState::Succeeded);
        }
        DiskLifecycleEvent::MonitorJoinFailed => {
            return complete_component(&mut lifecycle.monitor_join, DiskComponentState::Failed);
        }
        DiskLifecycleEvent::ReportSucceeded => {
            return complete_component(&mut lifecycle.report, DiskComponentState::Succeeded);
        }
        DiskLifecycleEvent::ReportFailed => {
            return complete_component(&mut lifecycle.report, DiskComponentState::Failed);
        }
        DiskLifecycleEvent::CleanupRequested { root } => {
            return request_cleanup(lifecycle, root);
        }
        DiskLifecycleEvent::CleanupCompleted { root, outcome } => {
            return complete_cleanup(lifecycle, root, outcome);
        }
        DiskLifecycleEvent::FinishRequested => {
            if !lifecycle.may_finish() {
                return false;
            }
            lifecycle.finished = true;
        }
    }
    true
}

fn complete_process_drain(lifecycle: &mut DiskLifecycle, state: DiskComponentState) -> bool {
    if !complete_component(&mut lifecycle.process_drain, state) {
        return false;
    }
    lifecycle.active = 0;
    true
}

fn complete_component(component: &mut DiskComponentState, state: DiskComponentState) -> bool {
    if *component != DiskComponentState::Pending {
        return false;
    }
    *component = state;
    true
}

fn request_cleanup(lifecycle: &mut DiskLifecycle, root: DiskRootId) -> bool {
    if lifecycle.active != 0
        || !all_safety_settled(lifecycle)
        || (root == DiskRootId::Delivery && lifecycle.report == DiskComponentState::Pending)
    {
        return false;
    }
    let Some(entry) = lifecycle.roots.iter_mut().find(|entry| entry.root == root) else {
        return false;
    };
    if entry.cleanup != DiskCleanupState::NotRequested {
        return false;
    }
    entry.cleanup = DiskCleanupState::Requested;
    true
}

fn complete_cleanup(
    lifecycle: &mut DiskLifecycle,
    root: DiskRootId,
    outcome: DiskCleanupOutcome,
) -> bool {
    let Some(index) = lifecycle.roots.iter().position(|entry| entry.root == root) else {
        return false;
    };
    if lifecycle.roots[index].cleanup != DiskCleanupState::Requested
        || (matches!(
            &outcome,
            DiskCleanupOutcome::Clean | DiskCleanupOutcome::Failed(_)
        ) && !all_safety_succeeded(lifecycle))
    {
        return false;
    }
    let diagnostic = match &outcome {
        DiskCleanupOutcome::Failed(message) => Some((WORKSPACE_CLEANUP_FAILED, message.clone())),
        DiskCleanupOutcome::Deferred(message) => {
            Some((WORKSPACE_CLEANUP_DEFERRED, message.clone()))
        }
        DiskCleanupOutcome::Clean | DiskCleanupOutcome::Retained => None,
    };
    lifecycle.roots[index].cleanup = DiskCleanupState::Completed(outcome);
    if let Some((code, message)) = diagnostic {
        add_error(lifecycle, code, message);
    }
    true
}

fn record_failure(lifecycle: &mut DiskLifecycle, mut failure: DiskFailure) {
    if lifecycle.stop.is_none() {
        lifecycle.secondary.append(&mut failure.secondary);
        failure.secondary.clear();
        lifecycle.stop = Some(failure);
        return;
    }
    let mut values = vec![failure.reason.to_secondary()];
    values.append(&mut failure.secondary);
    for value in values {
        if lifecycle
            .stop
            .as_ref()
            .is_some_and(|primary| failure_matches_secondary(primary, &value))
            || lifecycle.secondary.contains(&value)
        {
            continue;
        }
        lifecycle.secondary.push(value);
    }
}

fn add_error(lifecycle: &mut DiskLifecycle, code: &'static str, message: String) {
    let secondary = DiskSecondary::Error {
        code: code.into(),
        message,
    };
    if lifecycle
        .stop
        .as_ref()
        .is_some_and(|primary| failure_matches_secondary(primary, &secondary))
        || lifecycle.secondary.contains(&secondary)
    {
        return;
    }
    lifecycle.secondary.push(secondary);
}

fn failure_matches_secondary(failure: &DiskFailure, secondary: &DiskSecondary) -> bool {
    failure.reason.to_secondary() == *secondary
}

fn settled(state: DiskComponentState) -> bool {
    state != DiskComponentState::Pending
}

fn all_safety_settled(lifecycle: &DiskLifecycle) -> bool {
    settled(lifecycle.process_drain)
        && settled(lifecycle.output_drain)
        && settled(lifecycle.monitor_join)
}

fn all_safety_succeeded(lifecycle: &DiskLifecycle) -> bool {
    lifecycle.process_drain == DiskComponentState::Succeeded
        && lifecycle.output_drain == DiskComponentState::Succeeded
        && lifecycle.monitor_join == DiskComponentState::Succeeded
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_dispatch_transition_is_accepted_and_counted() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        assert!(apply_disk_lifecycle_event(
            &mut lifecycle,
            DiskLifecycleEvent::DispatchRequested,
        ));

        let snapshot = lifecycle.snapshot();
        assert_eq!(snapshot.active, 1);
        assert_eq!(snapshot.dispatched, 1);
    }

    #[test]
    fn direct_dispatch_rejects_either_independent_stop_gate() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        assert!(apply_disk_lifecycle_event(
            &mut lifecycle,
            DiskLifecycleEvent::MeasurementFailed {
                message: "stop before dispatch".into(),
            },
        ));

        assert!(!apply_disk_lifecycle_event(
            &mut lifecycle,
            DiskLifecycleEvent::DispatchRequested,
        ));

        let snapshot = lifecycle.snapshot();
        assert_eq!(snapshot.active, 0);
        assert_eq!(snapshot.dispatched, 0);
    }
}

#[cfg(test)]
mod counter_boundary_tests {
    use super::*;

    #[rstest::rstest]
    #[case(u64::MAX, 0)]
    #[case(0, u64::MAX)]
    fn dispatch_overflow_does_not_partially_increment_counters(
        #[case] active: u64,
        #[case] dispatched: u64,
    ) {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();
        lifecycle.active = active;
        lifecycle.dispatched = dispatched;
        let before = lifecycle.snapshot();

        let accepted = lifecycle.apply(DiskLifecycleEvent::DispatchRequested);

        let actual = lifecycle.snapshot();

        assert!(!accepted);
        assert_eq!(actual, before);
    }

    #[test]
    fn finished_lifecycle_rejects_dispatch_without_mutating_the_terminal_snapshot() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();
        let safety_before = lifecycle.safety_succeeded();

        let process_drained = lifecycle.apply(DiskLifecycleEvent::ProcessDrainSucceeded);
        let output_drained = lifecycle.apply(DiskLifecycleEvent::OutputDrainSucceeded);
        let monitor_joined = lifecycle.apply(DiskLifecycleEvent::MonitorJoinSucceeded);
        let safety_after = lifecycle.safety_succeeded();
        let report_delivered = lifecycle.apply(DiskLifecycleEvent::ReportSucceeded);
        let finished = lifecycle.apply(DiskLifecycleEvent::FinishRequested);
        let before = lifecycle.snapshot();

        let accepted = lifecycle.apply(DiskLifecycleEvent::DispatchRequested);

        let actual = lifecycle.snapshot();

        assert!(!safety_before);
        assert!(process_drained && output_drained && monitor_joined && safety_after);
        assert!(report_delivered && finished);
        assert!(!accepted);
        assert_eq!(actual, before);
    }

    #[rstest::rstest]
    #[case(
        DiskLifecycleEvent::ProcessDrainSucceeded,
        DiskLifecycleEvent::ProcessDrainSucceeded
    )]
    #[case(
        DiskLifecycleEvent::ProcessDrainSucceeded,
        DiskLifecycleEvent::ProcessDrainFailed
    )]
    #[case(
        DiskLifecycleEvent::OutputDrainSucceeded,
        DiskLifecycleEvent::OutputDrainFailed
    )]
    #[case(
        DiskLifecycleEvent::MonitorJoinSucceeded,
        DiskLifecycleEvent::MonitorJoinFailed
    )]
    #[case(DiskLifecycleEvent::ReportSucceeded, DiskLifecycleEvent::ReportFailed)]
    fn settled_components_reject_duplicate_terminal_events(
        #[case] first: DiskLifecycleEvent,
        #[case] duplicate: DiskLifecycleEvent,
    ) {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        let first_accepted = lifecycle.apply(first);
        let before = lifecycle.snapshot();

        let duplicate_accepted = lifecycle.apply(duplicate);

        let actual = lifecycle.snapshot();

        assert!(first_accepted);
        assert!(!duplicate_accepted);
        assert_eq!(actual, before);
    }

    #[test]
    fn repeated_error_evidence_does_not_duplicate_the_primary_failure() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        let accepted = lifecycle.apply(DiskLifecycleEvent::MeasurementFailed {
            message: "unavailable".into(),
        });
        let before = lifecycle.snapshot();

        add_error(
            &mut lifecycle,
            DISK_MEASUREMENT_FAILED,
            "unavailable".into(),
        );

        let actual = lifecycle.snapshot();

        assert!(accepted);
        assert_eq!(actual, before);
    }

    #[test]
    fn repeated_cleanup_error_evidence_is_retained_once() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();
        add_error(&mut lifecycle, WORKSPACE_CLEANUP_FAILED, "denied".into());
        let before = lifecycle.snapshot();

        add_error(&mut lifecycle, WORKSPACE_CLEANUP_FAILED, "denied".into());

        let actual = lifecycle.snapshot();
        let actual_2 = lifecycle.secondary.len();

        assert_eq!(actual, before);
        assert_eq!(actual_2, 1);
    }

    #[rstest::rstest]
    #[case(0, None)]
    #[case(1, Some(WORKSPACE_SIZE_EXCEEDED))]
    fn observation_preserves_the_policy_decision(
        #[case] owned_bytes: u64,
        #[case] code: Option<&str>,
    ) {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();
        let policy = DiskPolicy {
            max_owned_bytes: std::num::NonZeroU64::new(1).unwrap(),
            min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
        };

        let accepted = lifecycle.apply(DiskLifecycleEvent::Observation {
            policy,
            value: DiskObservation {
                owned_bytes,
                available_bytes: 2,
                measured_in: std::time::Duration::ZERO,
            },
        });

        let actual = lifecycle.stop.as_ref().map(DiskFailure::code);

        assert!(accepted);
        assert_eq!(actual, code);
    }

    #[test]
    fn process_drain_failure_settles_processes_and_records_the_failure() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        let dispatched = lifecycle.apply(DiskLifecycleEvent::DispatchRequested);

        let drained = lifecycle.apply(DiskLifecycleEvent::ProcessDrainFailed);

        let actual = lifecycle.stop.as_ref().unwrap().code();

        assert!(dispatched);
        assert!(drained);
        assert_eq!(lifecycle.active, 0);
        assert_eq!(lifecycle.process_drain, DiskComponentState::Failed);
        assert_eq!(actual, PROCESS_LIFECYCLE_FAILED);
    }

    #[rstest::rstest]
    #[case(DiskLifecycleEvent::MonitorJoinFailed, |state: &DiskLifecycle| state.monitor_join)]
    #[case(DiskLifecycleEvent::ReportFailed, |state: &DiskLifecycle| state.report)]
    fn failed_components_are_settled_once(
        #[case] event: DiskLifecycleEvent,
        #[case] component: fn(&DiskLifecycle) -> DiskComponentState,
    ) {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        let first_accepted = lifecycle.apply(event.clone());
        let settled = component(&lifecycle);
        let duplicate_accepted = lifecycle.apply(event);

        assert!(first_accepted);
        assert_eq!(settled, DiskComponentState::Failed);
        assert!(!duplicate_accepted);
    }

    #[test]
    fn cleanup_events_record_the_registered_root_completion() {
        let mut lifecycle = DiskLifecycle::new([DiskRootId::Execution]).unwrap();

        let process_drained = lifecycle.apply(DiskLifecycleEvent::ProcessDrainSucceeded);
        let output_drained = lifecycle.apply(DiskLifecycleEvent::OutputDrainSucceeded);
        let monitor_joined = lifecycle.apply(DiskLifecycleEvent::MonitorJoinSucceeded);

        let requested = lifecycle.apply(DiskLifecycleEvent::CleanupRequested {
            root: DiskRootId::Execution,
        });
        let pending_cleanup = lifecycle.roots[0].cleanup.clone();
        let completed = lifecycle.apply(DiskLifecycleEvent::CleanupCompleted {
            root: DiskRootId::Execution,
            outcome: DiskCleanupOutcome::Clean,
        });

        assert!(process_drained && output_drained && monitor_joined);
        assert!(requested);
        assert_eq!(pending_cleanup, DiskCleanupState::Requested);
        assert!(completed);
        assert_eq!(
            lifecycle.roots[0].cleanup,
            DiskCleanupState::Completed(DiskCleanupOutcome::Clean)
        );
    }

    #[test]
    fn finish_requires_the_safety_components_to_settle() {
        let mut lifecycle = DiskLifecycle::new([]).unwrap();

        let accepted = lifecycle.apply(DiskLifecycleEvent::FinishRequested);

        assert!(!accepted);
        assert!(!lifecycle.finished);
    }
}
