//! Owns execution cleanup evidence shared by normal and outer finalization.

#[cfg(test)]
mod quint;

use std::collections::BTreeMap;
use std::io;

use camino::Utf8PathBuf;
use hoimin_core::disk::{DiskCleanupOutcome, DiskComponentState, DiskLifecycleEvent, DiskRootId};
use hoimin_core::{DiskFailureReason, DiskLifecycleError, RunSummary};

use super::{
    CLEANUP_QUIESCENCE_UNPROVEN, CleanupThreadFailure, ShellDiskLifecycle,
    apply_execution_cleanup_evidence, cleanup_quiescence_proven, lifecycle_safety_succeeded,
    merge_lifecycle_stop,
};
use crate::process::{DisposalIssue, EnvironmentIssue};
use crate::report::delivery::ReportDelivery;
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
    environment_errors: Vec<EnvironmentIssue>,
    disk_primary: Option<DiskFailureReason>,
    measurement: FinalMeasurement,
    cleanup: ExecutionCleanup,
    end_available: EndAvailable,
}

impl ExecutionFinalization {
    pub(super) fn new() -> Result<Self, DiskLifecycleError> {
        ShellDiskLifecycle::new([DiskRootId::Execution, DiskRootId::Delivery]).map(|lifecycle| {
            Self {
                lifecycle,
                environment_errors: Vec::new(),
                disk_primary: None,
                measurement: FinalMeasurement::Quiescent(None),
                cleanup: ExecutionCleanup::NotAttempted(None),
                end_available: EndAvailable::NotObserved,
            }
        })
    }

    /// Both finalization paths share one deadline and the same failure policy.
    /// Service cleanup can fail even when workspace removal is safe.
    pub(super) async fn drain_commands(
        &mut self,
        git: &crate::target::git::GitRunner,
        process: &crate::process::ProcessHandler,
        deadline: tokio::time::Instant,
        errors: &mut Vec<String>,
    ) -> (bool, bool) {
        let git_result = git
            .drain_for_shutdown(deadline.saturating_duration_since(tokio::time::Instant::now()))
            .await;
        let report = process.drain_until(deadline).await;
        // Each drain snapshots the complete registry. Replacing the previous
        // observation removes resolved deferrals and avoids duplicate failures.
        self.environment_errors = report.environment_errors;
        errors.extend(report.secondary_errors);
        let reaped = report.all_reaped && git_result.is_ok();
        errors.extend(git_result.err());
        (reaped, report.output_drains_joined)
    }

    /// Consume the entire snapshot exactly once, through whichever shutdown
    /// path can report it. A missing workspace receipt leaves it pending.
    fn take_environment_diagnostic(&mut self) -> Option<String> {
        if self.environment_errors.is_empty() {
            return None;
        }
        Some(
            self.environment_errors
                .drain(..)
                .map(environment_diagnostic)
                .collect::<Vec<_>>()
                .join(", "),
        )
    }

    /// Preserve the successful workspace receipt even when a service failed.
    pub(super) fn cleanup_event(&mut self, event: hoimin_core::RunEvent) -> hoimin_core::RunEvent {
        use hoimin_core::RunEvent;
        match event {
            RunEvent::CleanupFinished(cleanup) => match self.take_environment_diagnostic() {
                Some(message) => RunEvent::EnvironmentCleanupFailed { cleanup, message },
                None => RunEvent::CleanupFinished(cleanup),
            },
            other => other,
        }
    }

    /// When no workspace receipt reached the machine, emit the same diagnostic
    /// directly. An unavailable sink or elapsed budget leaves the IDs in the
    /// returned error. Never retry a write whose acknowledgement was lost.
    pub(super) async fn report_remaining_environments(
        &mut self,
        report: &mut ReportDelivery,
        run_id: &str,
        budget: super::ShutdownBudget,
    ) -> Option<Result<hoimin_core::OutputEmitted, String>> {
        use hoimin_core::{
            Diagnostic, ENVIRONMENT_DESTROY_CODE, EffectId, EmitOutput, OutputEvent,
        };
        let message = self.take_environment_diagnostic()?;
        if report.is_quiescent()
            && tokio::time::Instant::now() < budget.deadline()
            && let Ok(Ok(receipt)) = budget
                .wait(report.handle(EmitOutput {
                    id: EffectId(u64::MAX),
                    event: OutputEvent::Diagnostic(Diagnostic::new(
                        run_id,
                        u64::MAX,
                        "error",
                        ENVIRONMENT_DESTROY_CODE,
                        &message,
                    )),
                }))
                .await
        {
            return Some(Ok(receipt));
        }
        Some(Err(message))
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

    pub(super) fn cleaned(&self) -> bool {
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
    pub(super) fn defer_cleanup(&mut self, root: Utf8PathBuf) -> bool {
        self.begin_cleanup_attempt()
            && self.apply(DiskLifecycleEvent::CleanupRequested {
                root: DiskRootId::Execution,
            })
            && self.complete_cleanup(Self::deferred_record(root), CLEANUP_QUIESCENCE_UNPROVEN)
    }

    pub(super) fn complete_cleanup(&mut self, record: CleanupRecord, error: &str) -> bool {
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
    fn both_paths_render_the_same_environment_evidence_once() {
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
        let mut inner = ExecutionFinalization::new().unwrap();
        inner.environment_errors = issues
            .into_iter()
            .enumerate()
            .map(|(i, kind)| EnvironmentIssue {
                id: format!("h{i}"),
                kind,
            })
            .collect();
        let mut outer = ExecutionFinalization::new().unwrap();
        outer
            .environment_errors
            .clone_from(&inner.environment_errors);
        let cleanup = CleanupFinished {
            id: EffectId(2),
            released_reservations: vec![],
        };
        assert_eq!(
            inner.cleanup_event(RunEvent::CleanupFinished(cleanup.clone())),
            RunEvent::EnvironmentCleanupFailed {
                cleanup,
                message: expected.join(", ")
            }
        );
        assert_eq!(inner.environment_errors, []);
        let mut errors = Vec::new();
        outer.observe_outer_drains(JOINED, &mut errors);
        assert_eq!(errors, Vec::<String>::new());
        assert_eq!(
            outer.take_environment_diagnostic(),
            Some(expected.join(", "))
        );
        assert_eq!(outer.environment_errors, []);
    }

    #[tokio::test]
    async fn disposal_routing_matches_lean() {
        use crate::report::ReportHandler;
        use hoimin_core::{CleanupFinished, EffectId, RunEvent};
        use std::sync::Arc;
        use std::time::Duration;
        let corpus = include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../formal/HoiminOracle/corpus/environment-disposal.jsonl"
        ));
        let mut count = 0;
        for line in corpus.lines() {
            let row: serde_json::Value = serde_json::from_str(line).unwrap();
            let Some(route) = row["route"].as_str() else {
                continue;
            };
            let mut owner = ExecutionFinalization::new().unwrap();
            if row["pending"].as_bool().unwrap() {
                owner.environment_errors.push(EnvironmentIssue {
                    id: "h1".into(),
                    kind: DisposalIssue::Failed(75),
                });
            }
            let inner = row["receipt"].as_bool().unwrap()
                && matches!(
                    owner.cleanup_event(RunEvent::CleanupFinished(CleanupFinished {
                        id: EffectId(1),
                        released_reservations: vec![],
                    })),
                    RunEvent::EnvironmentCleanupFailed { .. }
                );
            let grace = if row["delivered"].as_bool().unwrap() {
                Duration::from_secs(5)
            } else {
                Duration::ZERO
            };
            let budget = super::super::ShutdownBudget::after_observation_with_grace(
                super::super::ShutdownCause::Failure,
                tokio::time::Instant::now(),
                grace,
            );
            let mut report =
                ReportDelivery::new(ReportHandler::new(io::sink(), io::sink()), Arc::new(()));
            let delivery = owner
                .report_remaining_environments(&mut report, "run", budget)
                .await;
            let actual = match (inner, delivery) {
                (true, None) => "inner",
                (false, None) => "silent",
                (false, Some(Ok(_))) => "outer",
                (false, Some(Err(details))) => {
                    assert!(details.contains("h1"));
                    "retained"
                }
                _ => panic!("duplicate report: {row}"),
            };
            assert_eq!(actual, route, "{row}");
            assert_eq!(owner.take_environment_diagnostic(), None);
            count += 1;
        }
        assert_eq!(count, 8);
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
