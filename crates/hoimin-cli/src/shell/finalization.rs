//! Owns execution cleanup evidence shared by normal and outer finalization.

#[cfg(test)]
mod diagnostics;
#[cfg(test)]
mod quint;
mod roots;

use std::collections::BTreeMap;
use std::io;

use camino::Utf8PathBuf;
use hoimin_core::disk::{DiskCleanupOutcome, DiskComponentState, DiskLifecycleEvent, DiskRootId};
use hoimin_core::{
    DiskFailureReason, DiskLifecycleError, ENVIRONMENT_DESTROY_CODE, EffectFailed, EffectId,
    EmitOutput, ExitPolicy, OutputEmitted, OutputEvent, RunEvent, RunSummary,
};

use super::{
    ArchiveFailure, CLEANUP_QUIESCENCE_UNPROVEN, CleanupThreadFailure, ShellDiskLifecycle,
    apply_execution_cleanup_evidence, cleanup_quiescence_proven, lifecycle_safety_succeeded,
    merge_lifecycle_stop,
};
use crate::process::{DisposalIssue, EnvironmentIssue};
use crate::report::delivery::{FinalDiagnostics, ReportDelivery};
use crate::workspace::{CleanupDisposition, CleanupEvidence, CleanupRecord, FilesystemKey};

fn environment_diagnostic(issue: EnvironmentIssue) -> String {
    let EnvironmentIssue { id, kind } = issue;
    match kind {
        DisposalIssue::Deferred => format!("environment.destroy: {id} deferred before spawn"),
        DisposalIssue::AwaitingReceipt => format!("environment.destroy: {id} unconfirmed"),
        DisposalIssue::Failed(code) => {
            format!("environment.destroy for {id}: Exit({code}), output Complete")
        }
        DisposalIssue::Unconfirmed {
            termination,
            output,
        } => {
            format!("environment.destroy: {id} unconfirmed ({termination:?}, output {output:?})")
        }
        DisposalIssue::Supervisor(error) => {
            format!(
                "environment.destroy for {id}: {}: {}",
                error.code(),
                error.message()
            )
        }
    }
}

/// A drain may refresh a batch until the first write starts. From then on,
/// only the matching write-and-flush receipt can release its IDs. A dropped
/// waiter leaves the batch awaiting acknowledgement, never eligible for retry.
#[derive(Default)]
pub(super) enum EnvironmentReport {
    #[default]
    Empty,
    Pending(String),
    Awaiting {
        id: EffectId,
        message: String,
    },
    Acknowledged,
}

impl EnvironmentReport {
    fn snapshot(&mut self, issues: Vec<EnvironmentIssue>) {
        if matches!(self, Self::Empty | Self::Pending(_)) {
            *self = if issues.is_empty() {
                Self::Empty
            } else {
                Self::Pending(
                    issues
                        .into_iter()
                        .map(environment_diagnostic)
                        .collect::<Vec<_>>()
                        .join(", "),
                )
            };
        }
    }

    /// Preparing the machine's diagnostic preserves the workspace receipt
    /// and leaves the outer path available until actual output dispatch.
    pub(super) fn cleanup_event(&self, event: RunEvent) -> RunEvent {
        match (self, event) {
            (Self::Pending(message), RunEvent::CleanupFinished(cleanup)) => {
                RunEvent::EnvironmentCleanupFailed {
                    cleanup,
                    message: message.clone(),
                }
            }
            (_, other) => other,
        }
    }

    fn begin(&mut self, id: EffectId) -> bool {
        match self {
            Self::Pending(message) => {
                *self = Self::Awaiting {
                    id,
                    message: std::mem::take(message),
                };
                true
            }
            Self::Empty => true,
            Self::Awaiting { .. } | Self::Acknowledged => false,
        }
    }

    fn acknowledge(&mut self, receipt: &OutputEmitted) {
        if matches!(self, Self::Awaiting { id, .. } if *id == receipt.id) {
            *self = Self::Acknowledged;
        }
    }

    /// Track the machine diagnostic before the writer can receive any
    /// bytes. Other output cannot settle this batch.
    pub(super) async fn emit(
        &mut self,
        report: &mut ReportDelivery,
        request: EmitOutput,
    ) -> Result<OutputEmitted, EffectFailed> {
        if !matches!(&request.event, OutputEvent::Diagnostic(d) if d.code == ENVIRONMENT_DESTROY_CODE)
        {
            return report.handle(request).await;
        }
        if !self.begin(request.id) {
            return Err(EffectFailed {
                id: request.id,
                failure: hoimin_core::EffectFailure::ReportState {
                    message: "destroy diagnostic already attempted".into(),
                },
            });
        }
        let receipt = report.handle(request).await?;
        self.acknowledge(&receipt);
        Ok(receipt)
    }

    /// Settle the remaining batch once. An abandoned wait leaves its IDs
    /// available for recovery without authorizing a second attempt.
    async fn finish(&mut self, output: &mut FinalDiagnostics<'_>) -> DisposalStatus {
        if matches!(self, Self::Pending(_)) {
            self.begin(FinalDiagnostics::ID);
            if let Self::Awaiting { message, .. } = self
                && let Some(receipt) = output
                    .send("error", ENVIRONMENT_DESTROY_CODE, &*message)
                    .await
            {
                self.acknowledge(&receipt);
            }
        }
        match self {
            Self::Empty => DisposalStatus::Clean,
            Self::Acknowledged => DisposalStatus::Reported,
            Self::Pending(message) | Self::Awaiting { message, .. } => {
                DisposalStatus::Unconfirmed(message.clone())
            }
        }
    }
}

enum DisposalStatus {
    Clean,
    Reported,
    Unconfirmed(String),
}

/// Keep the command status and library diagnostics together until the
/// boundary. The CLI reads the code even when a library caller needs
/// the error text to identify unreleased resources.
#[derive(Debug)]
pub(crate) struct RunCompletion {
    pub(crate) exit_code: i32,
    error: Option<String>,
}

impl RunCompletion {
    pub(super) fn into_result(self) -> Result<i32, String> {
        self.error.map_or(Ok(self.exit_code), Err)
    }
}

impl From<Result<i32, String>> for RunCompletion {
    fn from(preparation: Result<i32, String>) -> Self {
        match preparation {
            Ok(exit_code) => Self {
                exit_code,
                error: None,
            },
            Err(error) => Self {
                exit_code: 2,
                error: Some(error),
            },
        }
    }
}

/// Keep the latest accepted machine snapshot separate from evidence
/// observed by the shell. Refreshing the snapshot cannot undo a failure
/// or interruption. The shutdown clock supplies no decision of its own.
#[derive(Default)]
pub(super) struct FinalOutcome {
    machine: ExitPolicy,
    archive_interrupted: bool,
    archive_cutoff: bool,
    reported_failure: bool,
    errors: Vec<String>,
}

impl FinalOutcome {
    /// Capture each accepted transition before dispatching its effects.
    /// A failure producing the next observation cannot erase this decision.
    pub(super) fn observe_machine(&mut self, policy: ExitPolicy) {
        self.machine = policy;
    }

    pub(super) fn fail(&mut self, error: String) {
        self.errors.push(error);
    }

    pub(super) fn close(&mut self, workspace: Result<(), String>, process: Result<(), String>) {
        if let Err(error) = workspace {
            self.fail(format!("workspace cleanup failed: {error}"));
        }
        if let Err(error) = process {
            self.fail(format!("process backend close failed: {error}"));
        }
    }

    /// Archive errors already have a diagnostic, so they add no library detail.
    pub(super) fn archive(&mut self, failure: Option<ArchiveFailure>) {
        match failure {
            Some(ArchiveFailure::Interrupted) => self.archive_interrupted = true,
            Some(ArchiveFailure::Cutoff) => self.archive_cutoff = true,
            Some(ArchiveFailure::Save) => self.reported_failure = true,
            None => {}
        }
    }

    fn disposal(&mut self, status: DisposalStatus) {
        match status {
            DisposalStatus::Clean => {}
            DisposalStatus::Reported => self.reported_failure = true,
            DisposalStatus::Unconfirmed(message) => self.fail(message),
        }
    }

    pub(super) fn diagnostic(&self) -> Option<String> {
        (!self.errors.is_empty()).then(|| self.errors.join("; "))
    }

    pub(super) fn complete(self) -> RunCompletion {
        // An archive cutoff supersedes a baseline verdict. Core owns the
        // priority of cancellation, infrastructure and incomplete outcomes.
        let policy = ExitPolicy {
            interrupted: self.machine.interrupted || self.archive_interrupted,
            infrastructure_error: self.machine.infrastructure_error
                || self.reported_failure
                || !self.errors.is_empty(),
            baseline_failed: self.machine.baseline_failed && !self.archive_cutoff,
            incomplete: self.machine.incomplete || self.archive_cutoff,
        };
        RunCompletion {
            exit_code: hoimin_core::exit_code_for(policy),
            error: self.diagnostic(),
        }
    }
}

impl super::ShellContext {
    /// Finish post-summary output under the original deadline. Metrics
    /// warnings do not change the outcome or acknowledge a destroy write.
    pub(super) async fn finish_reporting(
        &mut self,
        mut outcome: FinalOutcome,
        warnings: Vec<(&'static str, String)>,
        run_id: &str,
        deadline: tokio::time::Instant,
    ) -> RunCompletion {
        let mut output = self.report.final_diagnostics(run_id, deadline);
        for (code, message) in warnings {
            let _ = output.send("warning", code, message).await;
        }
        outcome.disposal(self.environment_report.finish(&mut output).await);
        let completion = outcome.complete();
        if let Some(error) = &completion.error {
            let _ = output.send("error", "run.finalization.failed", error).await;
        }
        output.finish().await;
        completion
    }

    /// Both finalization paths share one deadline and the same failure policy.
    /// Service cleanup can fail even when workspace removal is safe.
    pub(super) async fn drain_commands(
        &mut self,
        deadline: tokio::time::Instant,
        errors: &mut Vec<String>,
    ) -> (bool, bool) {
        let git_result = self
            .git
            .drain_for_shutdown(deadline.saturating_duration_since(tokio::time::Instant::now()))
            .await;
        let report = self.process.drain_until(deadline).await;
        self.environment_report.snapshot(report.environment_errors);
        errors.extend(report.secondary_errors);
        let reaped = report.all_reaped && git_result.is_ok();
        errors.extend(git_result.err());
        (reaped, report.output_drains_joined)
    }
}

/// Quiescence is independent of whether a joined scan produced a usable reading.
/// An unjoined scan remains unsafe even if a later observation succeeds.
enum FinalMeasurement {
    Quiescent(Option<u64>),
    Unjoined,
}

/// An attempt is recorded before lifecycle admission, including rejected requests.
/// A pre-attempt deferral can carry evidence without claiming removal was tried.
enum ExecutionCleanup {
    NotAttempted(Option<CleanupRecord>),
    Attempted(Option<CleanupRecord>),
    Completed(CleanupRecord),
}

enum EndAvailable {
    NotObserved,
    Unavailable,
    Available(BTreeMap<FilesystemKey, u64>),
}

#[derive(Clone, Copy)]
pub(super) struct DrainEvidence {
    pub(super) process_reaped: bool,
    pub(super) output_drained: bool,
    pub(super) monitor_joined: bool,
}

/// Keeps removal admission, actual observations and retained evidence together.
/// Lifecycle success is never inferred from a cleanup attempt or a joined task.
pub(super) struct ExecutionFinalization {
    lifecycle: ShellDiskLifecycle,
    disk_primary: Option<DiskFailureReason>,
    measurement: FinalMeasurement,
    cleanup: ExecutionCleanup,
    delivery: roots::DeliveryState,
    end_available: EndAvailable,
    quiescence_reported: bool,
}

impl ExecutionFinalization {
    pub(super) fn new() -> Result<Self, DiskLifecycleError> {
        ShellDiskLifecycle::new([DiskRootId::Execution, DiskRootId::Delivery]).map(|lifecycle| {
            Self {
                lifecycle,
                disk_primary: None,
                measurement: FinalMeasurement::Quiescent(None),
                cleanup: ExecutionCleanup::NotAttempted(None),
                delivery: roots::DeliveryState::default(),
                end_available: EndAvailable::NotObserved,
                quiescence_reported: false,
            }
        })
    }

    /// Only a previous observation of this cause suppresses the message.
    /// Removing the delivery root cannot certify a later resource close.
    fn defer_for_quiescence(&mut self) -> Option<String> {
        if std::mem::replace(&mut self.quiescence_reported, true) {
            return None;
        }
        Some(format!(
            "{}: {CLEANUP_QUIESCENCE_UNPROVEN}",
            hoimin_core::WORKSPACE_CLEANUP_DEFERRED
        ))
    }

    pub(super) fn apply(&mut self, event: DiskLifecycleEvent) -> bool {
        self.lifecycle.apply(event)
    }

    /// Keep the typed primary evidence for merging with the compact report projection.
    pub(super) fn record_disk_primary(&mut self, reason: &DiskFailureReason) {
        self.disk_primary.get_or_insert_with(|| reason.clone());
    }

    pub(super) fn disk_primary(&self) -> Option<&DiskFailureReason> {
        self.disk_primary.as_ref()
    }

    pub(super) fn snapshot(&self) -> hoimin_core::DiskLifecycleSnapshot {
        self.lifecycle.snapshot()
    }

    pub(super) fn safety_proven(&self) -> bool {
        lifecycle_safety_succeeded(&self.lifecycle) && self.measurement_quiescent()
    }

    pub(super) fn inner_drains_pending(&self) -> bool {
        self.snapshot().monitor_join == DiskComponentState::Pending
    }

    fn measurement_quiescent(&self) -> bool {
        matches!(self.measurement, FinalMeasurement::Quiescent(_))
    }

    pub(super) fn observe_measurement(
        &mut self,
        result: Result<io::Result<u64>, CleanupThreadFailure>,
    ) -> io::Result<()> {
        match result {
            Ok(Ok(bytes)) => {
                if let FinalMeasurement::Quiescent(reading) = &mut self.measurement {
                    *reading = Some(bytes);
                }
                Ok(())
            }
            Ok(Err(error)) => Err(error),
            Err(error) => {
                if error != CleanupThreadFailure::ExpiredBeforeStart {
                    self.measurement = FinalMeasurement::Unjoined;
                }
                Err(io::Error::new(io::ErrorKind::TimedOut, error.to_string()))
            }
        }
    }

    fn drain_events(evidence: DrainEvidence) -> [(DiskLifecycleEvent, &'static str); 3] {
        [
            (
                if evidence.process_reaped {
                    DiskLifecycleEvent::ProcessDrainSucceeded
                } else {
                    DiskLifecycleEvent::ProcessDrainFailed
                },
                "process drain",
            ),
            (
                if evidence.output_drained {
                    DiskLifecycleEvent::OutputDrainSucceeded
                } else {
                    DiskLifecycleEvent::OutputDrainFailed
                },
                "output drain",
            ),
            (
                if evidence.monitor_joined {
                    DiskLifecycleEvent::MonitorJoinSucceeded
                } else {
                    DiskLifecycleEvent::MonitorJoinFailed
                },
                "monitor join",
            ),
        ]
    }

    pub(super) fn observe_inner_drains(&mut self, evidence: DrainEvidence) -> Result<bool, String> {
        for (event, component) in Self::drain_events(evidence) {
            if !self.apply(event) {
                return Err(format!("disk lifecycle rejected {component} completion"));
            }
        }
        Ok(self.safety_proven())
    }

    /// Settle only pending lifecycle components; prior failure remains authoritative.
    /// Fresh observations still gate removal even when a component settled earlier.
    pub(super) fn observe_outer_drains(
        &mut self,
        evidence: DrainEvidence,
        errors: &mut Vec<String>,
    ) -> bool {
        let snapshot = self.snapshot();
        let states = [
            snapshot.process_drain,
            snapshot.output_drain,
            snapshot.monitor_join,
        ];
        for ((event, component), state) in Self::drain_events(evidence).into_iter().zip(states) {
            errors.extend(
                (state == DiskComponentState::Pending && !self.apply(event)).then(
                    // Pending components accept their completion; FinishRequested requires all
                    // components settled. Keep this diagnostic if those lifecycle rules change.
                    #[cfg_attr(coverage_nightly, coverage(off))]
                    || format!("disk lifecycle rejected outer {component} completion"),
                ),
            );
        }
        cleanup_quiescence_proven([
            evidence.process_reaped,
            evidence.output_drained,
            evidence.monitor_joined,
            self.measurement_quiescent(),
        ]) && self.safety_proven()
    }

    pub(super) fn observe_end_available(
        &mut self,
        query: impl FnOnce() -> io::Result<BTreeMap<FilesystemKey, u64>>,
    ) -> io::Result<()> {
        if !matches!(self.end_available, EndAvailable::NotObserved) {
            return Ok(());
        }
        self.end_available = EndAvailable::Unavailable;
        self.end_available = EndAvailable::Available(query()?);
        Ok(())
    }

    pub(super) fn end_available_bytes(&self, key: FilesystemKey) -> Option<u64> {
        match &self.end_available {
            EndAvailable::Available(values) => values.get(&key).copied(),
            EndAvailable::NotObserved | EndAvailable::Unavailable => None,
        }
    }

    pub(super) fn cleanup_attempted(&self) -> bool {
        !matches!(self.cleanup, ExecutionCleanup::NotAttempted(_))
    }

    fn cleaned(&self) -> bool {
        matches!(&self.cleanup, ExecutionCleanup::Completed(record) if matches!(record.disposition, CleanupDisposition::Clean))
    }

    fn begin_cleanup_attempt(&mut self) -> bool {
        match &mut self.cleanup {
            ExecutionCleanup::NotAttempted(record) => {
                let record = record.take();
                // Move retained evidence into the attempt before admission can fail.
                self.cleanup = ExecutionCleanup::Attempted(record);
                true
            }
            ExecutionCleanup::Attempted(_) | ExecutionCleanup::Completed(_) => false,
        }
    }

    /// Admit actual removal only after every owned source of I/O is quiescent.
    /// A refused attempt remains terminal even if later observations succeed.
    pub(super) fn request_cleanup(&mut self) -> bool {
        self.begin_cleanup_attempt()
            && self.safety_proven()
            && self.apply(DiskLifecycleEvent::CleanupRequested {
                root: DiskRootId::Execution,
            })
    }

    /// Record deferred cleanup without granting permission to touch the root.
    fn defer_cleanup(&mut self, root: Utf8PathBuf) -> bool {
        self.begin_cleanup_attempt()
            && self.apply(DiskLifecycleEvent::CleanupRequested {
                root: DiskRootId::Execution,
            })
            && self.complete_cleanup(Self::deferred_record(root), CLEANUP_QUIESCENCE_UNPROVEN)
    }

    fn complete_cleanup(&mut self, record: CleanupRecord, error: &str) -> bool {
        let outcome = match record.disposition {
            CleanupDisposition::Clean => DiskCleanupOutcome::Clean,
            CleanupDisposition::Failed => DiskCleanupOutcome::Failed(error.to_owned()),
            CleanupDisposition::Deferred(_) => DiskCleanupOutcome::Deferred(error.to_owned()),
        };
        let allowed =
            matches!(record.disposition, CleanupDisposition::Deferred(_)) || self.safety_proven();
        let accepted = allowed
            && self.apply(DiskLifecycleEvent::CleanupCompleted {
                root: DiskRootId::Execution,
                outcome,
            });
        self.cleanup = if accepted {
            ExecutionCleanup::Completed(record)
        } else {
            ExecutionCleanup::Attempted(Some(record))
        };
        accepted
    }

    pub(super) fn defer_without_attempt(&mut self, root: Utf8PathBuf) {
        debug_assert!(!self.cleanup_attempted());
        self.cleanup = ExecutionCleanup::NotAttempted(Some(Self::deferred_record(root)));
    }

    fn deferred_record(root: Utf8PathBuf) -> CleanupRecord {
        CleanupRecord {
            disposition: CleanupDisposition::Deferred(None),
            evidence: CleanupEvidence {
                examined_entries: 0,
                removed_entries: 0,
                details: vec![CLEANUP_QUIESCENCE_UNPROVEN.to_owned()],
                omitted_detail_count: 0,
                remaining_root: Some(root),
            },
        }
    }

    pub(super) fn project_summary(&self, summary: &mut RunSummary) {
        summary.disk.removed_logical_bytes = if self.cleaned() {
            match self.measurement {
                FinalMeasurement::Quiescent(reading) => reading,
                FinalMeasurement::Unjoined => None,
            }
        } else {
            None
        };
        let record = match &self.cleanup {
            ExecutionCleanup::NotAttempted(record) | ExecutionCleanup::Attempted(record) => {
                record.as_ref()
            }
            ExecutionCleanup::Completed(record) => Some(record),
        };
        if let Some(report) = summary
            .disk
            .cleanup
            .iter_mut()
            .find(|report| report.root_id == "execution")
        {
            apply_execution_cleanup_evidence(report, record);
        }
        if let Some(failure) = self.snapshot().stop {
            merge_lifecycle_stop(summary, self.disk_primary(), failure);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    const JOINED: DrainEvidence = DrainEvidence {
        process_reaped: true,
        output_drained: true,
        monitor_joined: true,
    };

    #[test]
    fn preparing_the_diagnostic_preserves_all_environment_evidence() {
        use hoimin_core::{
            CleanupFinished, EffectFailed, EffectId, ProcessOutputState, ProcessTermination,
            RunEvent,
        };
        let failure = EffectFailed::other(EffectId(1), "process.spawn", "unavailable");
        let issues = [
            DisposalIssue::Deferred,
            DisposalIssue::AwaitingReceipt,
            DisposalIssue::Failed(75),
            DisposalIssue::Unconfirmed {
                termination: ProcessTermination::Timeout,
                output: ProcessOutputState::CloseTimedOut,
            },
            DisposalIssue::Supervisor(Box::new(failure.failure)),
        ];
        let expected = [
            "environment.destroy: h0 deferred before spawn",
            "environment.destroy: h1 unconfirmed",
            "environment.destroy for h2: Exit(75), output Complete",
            "environment.destroy: h3 unconfirmed (Timeout, output CloseTimedOut)",
            "environment.destroy for h4: process.spawn: unavailable",
        ];
        let mut report = EnvironmentReport::default();
        report.snapshot(
            issues
                .into_iter()
                .enumerate()
                .map(|(i, kind)| EnvironmentIssue {
                    id: format!("h{i}"),
                    kind,
                })
                .collect(),
        );
        let cleanup = CleanupFinished {
            id: EffectId(2),
            released_reservations: vec![],
        };
        assert_eq!(
            report.cleanup_event(RunEvent::CleanupFinished(cleanup.clone())),
            RunEvent::EnvironmentCleanupFailed {
                cleanup,
                message: expected.join(", ")
            }
        );
        assert!(
            matches!(report, EnvironmentReport::Pending(message) if message == expected.join(", "))
        );
    }

    fn record(disposition: CleanupDisposition) -> CleanupRecord {
        CleanupRecord {
            disposition,
            evidence: CleanupEvidence {
                examined_entries: 7,
                removed_entries: 5,
                details: vec!["observed cleanup".to_owned()],
                omitted_detail_count: 0,
                remaining_root: None,
            },
        }
    }

    fn summary() -> RunSummary {
        let mut disk = hoimin_core::DiskRunSummary::unmeasured(8, 10);
        disk.cleanup.push(hoimin_core::DiskCleanupReport {
            root_id: "execution".to_owned(),
            owner: "hoimin".to_owned(),
            status: hoimin_core::DiskCleanupStatus::Retained,
            examined_entries: 0,
            removed_entries: 0,
            details: Vec::new(),
            omitted_detail_count: 0,
            remaining_root: None,
        });
        RunSummary {
            resolved_mutant_timeout: None,
            schema_version: hoimin_core::REPORT_SCHEMA_VERSION,
            sequence: 1,
            run_id: "test".to_owned(),
            counts: hoimin_core::MutationSummary::default(),
            complete: true,
            exit_code: 0,
            disk,
            verification_selection: None,
        }
    }

    #[rstest::rstest]
    fn inner_and_outer_observations_require_each_drain(
        #[values(0_u8, 1, 2, 3, 4, 5, 6, 7)] flags: u8,
    ) {
        let evidence = DrainEvidence {
            process_reaped: flags & 1 != 0,
            output_drained: flags & 2 != 0,
            monitor_joined: flags & 4 != 0,
        };
        let mut inner = ExecutionFinalization::new().unwrap();
        let mut outer = ExecutionFinalization::new().unwrap();
        let mut errors = Vec::new();

        assert_eq!(inner.observe_inner_drains(evidence).unwrap(), flags == 7);
        assert_eq!(
            outer.observe_outer_drains(evidence, &mut errors),
            flags == 7
        );
        assert_eq!(errors, Vec::<String>::new());
        assert_eq!(inner.snapshot(), outer.snapshot());
        // A later successful retry cannot erase an accepted failure.
        assert_eq!(inner.observe_outer_drains(JOINED, &mut errors), flags == 7);
        assert_eq!(errors, Vec::<String>::new());
    }

    #[test]
    fn an_unjoined_scan_cannot_be_replaced_by_later_success() {
        let mut owner = ExecutionFinalization::new().unwrap();

        assert!(owner.observe_inner_drains(JOINED).unwrap());
        owner.observe_measurement(Ok(Ok(100))).unwrap();
        assert!(
            owner
                .observe_measurement(Err(CleanupThreadFailure::TimedOut))
                .is_err()
        );
        owner.observe_measurement(Ok(Ok(200))).unwrap();
        assert!(!owner.safety_proven());
        assert!(!owner.observe_outer_drains(JOINED, &mut Vec::new()));
        assert!(!owner.request_cleanup());
        assert!(!owner.complete_cleanup(record(CleanupDisposition::Clean), ""));
        assert!(!owner.cleaned());
        let mut summary = summary();
        owner.project_summary(&mut summary);
        assert_eq!(summary.disk.removed_logical_bytes, None);
    }

    #[test]
    fn deferred_admission_never_grants_unjoined_measurement_removal() {
        let mut owner = ExecutionFinalization::new().unwrap();

        assert!(
            owner
                .observe_measurement(Err(CleanupThreadFailure::TimedOut))
                .is_err()
        );
        assert!(!owner.observe_inner_drains(JOINED).unwrap());
        assert!(owner.defer_cleanup("retained/root".into()));
        assert!(!owner.safety_proven());
        assert!(!owner.request_cleanup());
        assert!(!owner.cleaned());
        let mut summary = summary();
        owner.project_summary(&mut summary);
        assert_eq!(
            summary.disk.cleanup[0].status,
            hoimin_core::DiskCleanupStatus::Deferred
        );
        assert_eq!(summary.disk.removed_logical_bytes, None);
    }

    #[test]
    fn a_joined_failed_measurement_is_quiescent_but_has_no_bytes() {
        let mut owner = ExecutionFinalization::new().unwrap();

        assert!(
            owner
                .observe_measurement(Ok(Err(io::Error::other("measurement failed"))))
                .is_err()
        );
        assert!(owner.observe_inner_drains(JOINED).unwrap());
        assert!(owner.request_cleanup());
        assert!(owner.complete_cleanup(record(CleanupDisposition::Clean), ""));
        let mut summary = summary();
        owner.project_summary(&mut summary);
        assert_eq!(summary.disk.removed_logical_bytes, None);
        assert!(owner.cleaned());
    }

    #[test]
    fn rejected_attempt_is_retained_after_outer_observations() {
        let mut owner = ExecutionFinalization::new().unwrap();
        owner.defer_without_attempt("retained/root".into());

        assert!(!owner.cleanup_attempted());
        assert!(!owner.request_cleanup());
        assert!(owner.cleanup_attempted());
        assert!(owner.observe_outer_drains(JOINED, &mut Vec::new()));
        assert!(!owner.request_cleanup());
        assert!(!owner.cleaned());
        let mut summary = summary();
        owner.project_summary(&mut summary);
        assert_eq!(
            summary.disk.cleanup[0].status,
            hoimin_core::DiskCleanupStatus::Deferred
        );
        assert_eq!(
            summary.disk.cleanup[0].remaining_root.as_deref(),
            Some("retained/root")
        );
    }

    fn cleanup_after_drains(
        observe: fn(&mut ExecutionFinalization) -> bool,
    ) -> ExecutionFinalization {
        let mut owner = ExecutionFinalization::new().unwrap();
        owner.observe_measurement(Ok(Ok(123))).unwrap();
        assert!(observe(&mut owner));
        assert!(owner.request_cleanup());
        assert!(owner.complete_cleanup(record(CleanupDisposition::Clean), ""));
        assert!(!owner.request_cleanup());
        owner
    }

    fn inner_drains(owner: &mut ExecutionFinalization) -> bool {
        owner.observe_inner_drains(JOINED).unwrap()
    }

    fn outer_drains(owner: &mut ExecutionFinalization) -> bool {
        owner.observe_outer_drains(JOINED, &mut Vec::new())
    }

    #[rstest::rstest]
    #[case::inner(inner_drains)]
    #[case::outer(outer_drains)]
    fn cleanup_projects_the_observed_record(
        #[case] observe: fn(&mut ExecutionFinalization) -> bool,
    ) {
        let owner = cleanup_after_drains(observe);
        let mut summary = summary();

        owner.project_summary(&mut summary);

        assert_eq!(summary.disk.removed_logical_bytes, Some(123));
        assert_eq!(summary.disk.cleanup[0].examined_entries, 7);
    }

    #[test]
    fn normal_and_outer_cleanup_project_the_same_observed_record() {
        let inner = cleanup_after_drains(inner_drains);
        let outer = cleanup_after_drains(outer_drains);
        let mut inner_summary = summary();
        let mut outer_summary = summary();

        inner.project_summary(&mut inner_summary);
        outer.project_summary(&mut outer_summary);

        assert_eq!(inner_summary, outer_summary);
    }

    #[test]
    fn failed_free_space_observation_is_not_retried_or_reported_as_zero() {
        let mut owner = ExecutionFinalization::new().unwrap();
        let calls = Cell::new(0);
        let first = observe_test_free_space(&mut owner, &mut || {
            calls.set(calls.get() + 1);
            Err(io::Error::other("free space unavailable"))
        });

        assert!(first.is_err());
        // Once an unavailable reading is recorded, a second query must never run.
        let mut unexpected_query = Box::new(
            #[cfg_attr(coverage_nightly, coverage(off))]
            || panic!("free space observation was retried"),
        );
        observe_test_free_space(&mut owner, &mut unexpected_query).unwrap();
        assert_eq!(calls.get(), 1);
        assert_eq!(owner.end_available_bytes(FilesystemKey(1)), None);
    }

    #[test]
    fn repeated_inner_drain_completion_reports_the_rejected_component() {
        let mut owner = ExecutionFinalization::new().unwrap();
        let observed_1 = owner.observe_inner_drains(JOINED).unwrap();
        let previous = owner.snapshot();
        let error = owner.observe_inner_drains(JOINED).unwrap_err();
        let observed_2 = (error).clone();
        let observed_3 = owner.snapshot();

        assert!(observed_1);
        assert_eq!(
            observed_2,
            "disk lifecycle rejected process drain completion"
        );
        assert_eq!(observed_3, previous);
    }

    #[test]
    fn an_unjoined_measurement_after_cleanup_cannot_claim_removed_bytes() {
        let mut owner = cleanup_after_drains(inner_drains);
        let error = owner
            .observe_measurement(Err(CleanupThreadFailure::TimedOut))
            .unwrap_err();
        let observed_1 = error.kind();
        let mut summary = summary();
        owner.project_summary(&mut summary);
        let observed_2 = owner.cleaned();
        let observed_3 = summary.disk.removed_logical_bytes;

        assert_eq!(observed_1, io::ErrorKind::TimedOut);
        assert!(observed_2);
        assert_eq!(observed_3, None);
    }

    #[test]
    fn summary_projection_preserves_the_other_root_evidence() {
        let owner = cleanup_after_drains(inner_drains);
        let mut summary = summary();
        let mut other = summary.disk.cleanup[0].clone();
        other.root_id = "delivery".to_owned();
        other.details = vec!["preserve unrelated evidence".to_owned()];
        summary.disk.cleanup.insert(0, other.clone());
        owner.project_summary(&mut summary);

        assert_eq!(summary.disk.cleanup[0], other);
        assert_eq!(summary.disk.cleanup[1].examined_entries, 7);
        assert_eq!(summary.disk.removed_logical_bytes, Some(123));
    }

    #[test]
    fn summary_projection_handles_a_report_without_execution_cleanup() {
        let owner = cleanup_after_drains(inner_drains);
        let mut summary = summary();
        summary.disk.cleanup.clear();
        owner.project_summary(&mut summary);

        assert_eq!(summary.disk.cleanup, Vec::new());
        assert_eq!(summary.disk.removed_logical_bytes, Some(123));
    }

    fn observe_test_free_space(
        owner: &mut ExecutionFinalization,
        query: &mut dyn FnMut() -> io::Result<BTreeMap<FilesystemKey, u64>>,
    ) -> io::Result<()> {
        owner.observe_end_available(query)
    }

    #[test]
    fn a_successful_free_space_observation_preserves_an_actual_zero_reading() {
        let mut owner = ExecutionFinalization::new().unwrap();
        observe_test_free_space(&mut owner, &mut || {
            Ok(BTreeMap::from([(FilesystemKey(1), 0)]))
        })
        .unwrap();

        let actual = owner.end_available_bytes(FilesystemKey(1));
        let actual_2 = owner.end_available_bytes(FilesystemKey(2));

        assert_eq!(actual, Some(0));
        assert_eq!(actual_2, None);
    }
}
