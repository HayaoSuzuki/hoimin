//! Both the machine and recovery can reach a root. Claim each request
//! before awaiting removal and record its receipt before acknowledging output.
use std::sync::Arc;

use hoimin_core::disk::{DiskCleanupOutcome, DiskComponentState, DiskLifecycleEvent, DiskRootId};
use hoimin_core::{EffectFailed, EffectId, RunEvent};

use super::{ExecutionFinalization, FinalOutcome};
use crate::shell::{
    CLEANUP_QUIESCENCE_UNPROVEN, ManagedCleanupOutcome, RunControl, ShellContext, ShutdownBudget,
    cleanup_managed_root, delivery_cleanup_secondary_errors,
};
use crate::workspace::CleanupDisposition;

/// The writer can be released before cleanup is requested. A request
/// consumes removal authority even when the disk lifecycle rejects it.
#[derive(Default, PartialEq, Eq)]
pub(super) enum DeliveryState {
    #[default]
    Pending,
    Released,
    Requested,
}

enum Delivery {
    Summary { written: bool },
    Recovery { released: bool },
}

enum ExecutionFailure {
    Failed(String),
    Deferred(String),
}

impl ExecutionFinalization {
    /// The machine owns a cleanup effect. Recovery after an abandoned
    /// effect uses the same admission and removal without emitting an event.
    pub(in crate::shell) async fn execution_receipt(
        &mut self,
        context: &mut ShellContext,
        control: &RunControl,
        budget: &ShutdownBudget,
        id: EffectId,
        errors: &mut Vec<String>,
    ) -> Result<Option<RunEvent>, String> {
        if !self.safety_proven() || self.cleaned() {
            return Ok(None);
        }
        #[cfg(test)]
        {
            control.observe_finalization_event("workspace_cleanup_requested_once");
            if control.take_duplicate_execution_cleanup_request() && !self.request_cleanup() {
                return Err("disk lifecycle rejected injected execution cleanup request".into());
            }
        }
        let (code, error) = match self.remove_execution(context, control, budget).await? {
            None => {
                #[cfg(test)]
                control.observe_finalization_event("workspace_absent");
                return Ok(None);
            }
            Some(ExecutionFailure::Failed(error)) => (hoimin_core::WORKSPACE_CLEANUP_FAILED, error),
            Some(ExecutionFailure::Deferred(error)) => {
                errors.push(error.clone());
                (hoimin_core::WORKSPACE_CLEANUP_DEFERRED, error)
            }
        };
        Ok(Some(RunEvent::EffectFailed(EffectFailed::other(
            id, code, error,
        ))))
    }

    async fn remove_execution(
        &mut self,
        context: &mut ShellContext,
        control: &RunControl,
        budget: &ShutdownBudget,
    ) -> Result<Option<ExecutionFailure>, String> {
        #[cfg(not(test))]
        let _ = control;
        context.analyzer.release_candidate_spool();
        context.spool_dir.release_execution_spool();
        if !self.request_cleanup() {
            return Err("disk lifecycle rejected execution cleanup request".into());
        }
        let root = &context.spool_dir.execution_root;
        #[cfg(test)]
        let result = {
            use crate::shell::{CleanupThreadFailure, recordless_cleanup_outcome};
            if control.take_execution_cleanup_failed_without_record() {
                recordless_cleanup_outcome(
                    &CleanupThreadFailure::Spawn("injected cleanup thread failure".to_owned()),
                    Some(root.path().to_owned()),
                )
            } else if control.take_execution_cleanup_deferred() {
                recordless_cleanup_outcome(&CleanupThreadFailure::TimedOut, None)
            } else {
                cleanup_managed_root(Arc::clone(root), budget).await
            }
        };
        #[cfg(not(test))]
        let result = cleanup_managed_root(Arc::clone(root), budget).await;
        let ManagedCleanupOutcome { record, error } = result;
        let disposition = record.disposition;
        if !self.complete_cleanup(record, &error) {
            return Err("disk lifecycle rejected execution cleanup completion".into());
        }
        Ok(match disposition {
            CleanupDisposition::Clean => None,
            CleanupDisposition::Failed => Some(ExecutionFailure::Failed(error)),
            CleanupDisposition::Deferred(_) => {
                root.abandon_for_janitor("execution-root cleanup did not complete".to_owned());
                Some(ExecutionFailure::Deferred(error))
            }
        })
    }

    /// Settle the report before releasing the delivery spool. The machine
    /// can acknowledge its final output only after this step succeeds.
    pub(in crate::shell) async fn finish_delivery(
        &mut self,
        roots: &crate::shell::ManagedShellRoots,
        control: &RunControl,
        budget: &ShutdownBudget,
        emitted: Result<hoimin_core::OutputEmitted, EffectFailed>,
        flushed: std::io::Result<()>,
        errors: &mut Vec<String>,
    ) -> Result<hoimin_core::OutputEmitted, String> {
        let written = emitted.is_ok() && flushed.is_ok();
        let cleanup = self
            .settle_delivery(roots, control, budget, Delivery::Summary { written })
            .await?;
        let receipt = match emitted {
            Ok(receipt) => Some(receipt),
            Err(error) => {
                errors.push(format!("report.finalization.failed: {error:?}"));
                None
            }
        };
        if let Err(error) = flushed {
            errors.push(format!(
                "report.finalization.failed: report flush before delivery cleanup failed: {error}"
            ));
        }
        errors.extend(cleanup);
        if !errors.is_empty() {
            return Err(std::mem::take(errors).join("; "));
        }
        if !self.apply(DiskLifecycleEvent::FinishRequested) {
            return Err("disk lifecycle rejected run completion".into());
        }
        Ok(receipt.expect("successful finalization retains output acknowledgement"))
    }

    /// An abandoned delivery may still own the writer. Rejoin it under
    /// the original budget before archive settlement or root recovery.
    pub(in crate::shell) async fn release_report(
        &mut self,
        context: &mut ShellContext,
        budget: &ShutdownBudget,
        errors: &mut Vec<String>,
    ) {
        if self.delivery != DeliveryState::Pending
            || tokio::time::Instant::now() >= budget.deadline()
        {
            return;
        }
        let Ok(result) = budget.wait(context.report.flush()).await else {
            errors.push(budget.expiry_error(0, 1));
            return;
        };
        if let Err(error) = result {
            errors.push(format!(
                "report flush before delivery cleanup failed: {error}"
            ));
        }
        if context.report.is_quiescent() {
            self.delivery = DeliveryState::Released;
        }
    }

    /// Closing a resource can fail even after the delivery root was removed.
    /// Preserve that observation independently of the removal receipt.
    pub(in crate::shell) async fn recover_roots(
        &mut self,
        context: &mut ShellContext,
        control: &RunControl,
        budget: &ShutdownBudget,
        workspace_released: bool,
        outcome: &mut FinalOutcome,
    ) {
        if !self.cleanup_attempted() {
            if workspace_released {
                match self.remove_execution(context, control, budget).await {
                    Ok(None) => {}
                    Ok(Some(
                        ExecutionFailure::Failed(error) | ExecutionFailure::Deferred(error),
                    ))
                    | Err(error) => outcome.fail(error),
                }
            } else if !self.defer_cleanup(context.spool_dir.execution_root.path().to_owned()) {
                outcome.fail("disk lifecycle rejected deferred execution cleanup".into());
            }
        }
        if !self.cleaned() {
            let reason = if workspace_released {
                "execution-root cleanup was already attempted"
            } else {
                CLEANUP_QUIESCENCE_UNPROVEN
            };
            context
                .spool_dir
                .execution_root
                .abandon_for_janitor(reason.to_owned());
        }
        let released = workspace_released
            && self.delivery != DeliveryState::Pending
            && context.report.is_quiescent();
        match self
            .settle_delivery(
                &context.spool_dir,
                control,
                budget,
                Delivery::Recovery { released },
            )
            .await
        {
            Ok(errors) => {
                for error in errors {
                    outcome.fail(error);
                }
            }
            Err(error) => outcome.fail(error),
        }
    }

    async fn settle_delivery(
        &mut self,
        roots: &crate::shell::ManagedShellRoots,
        control: &RunControl,
        budget: &ShutdownBudget,
        delivery: Delivery,
    ) -> Result<Vec<String>, String> {
        #[cfg(not(test))]
        let _ = control;
        let root = &roots.delivery_root;
        let safe =
            self.safety_proven() && !matches!(delivery, Delivery::Recovery { released: false });
        if self.delivery == DeliveryState::Requested {
            return Ok(if safe {
                Vec::new()
            } else {
                self.defer_for_quiescence().into_iter().collect()
            });
        }
        if self.snapshot().report == DiskComponentState::Pending {
            let event = if matches!(delivery, Delivery::Summary { written: true }) {
                DiskLifecycleEvent::ReportSucceeded
            } else {
                DiskLifecycleEvent::ReportFailed
            };
            if !self.apply(event) {
                return Err("disk lifecycle rejected report completion".into());
            }
        }
        if safe || matches!(delivery, Delivery::Summary { .. }) {
            roots.release_delivery_spool();
        }
        #[cfg(test)]
        {
            if matches!(delivery, Delivery::Summary { .. }) {
                control.before_delivery_cleanup(root);
            }
            control.observe_finalization_event("delivery_cleanup_requested_once");
        }
        self.delivery = DeliveryState::Requested;
        if !self.apply(DiskLifecycleEvent::CleanupRequested {
            root: DiskRootId::Delivery,
        }) {
            root.abandon_for_janitor("delivery cleanup request rejected".into());
            return Err("disk lifecycle rejected delivery cleanup request".into());
        }
        let mut errors = Vec::new();
        let outcome = if safe {
            let result = cleanup_managed_root(Arc::clone(root), budget).await;
            let outcome = result.disk_outcome();
            if result.record.disposition == CleanupDisposition::Clean {
                errors.extend(delivery_cleanup_secondary_errors(&result.record));
                #[cfg(test)]
                {
                    control.observe_finalization_event("delivery_root_absent");
                    if matches!(delivery, Delivery::Summary { .. }) {
                        control.observe_finalization_event("delivery_workspace_absent");
                    }
                }
            } else {
                root.abandon_for_janitor("delivery-root cleanup did not complete".into());
                errors.push(result.error);
            }
            outcome
        } else {
            root.abandon_for_janitor(CLEANUP_QUIESCENCE_UNPROVEN.to_owned());
            errors.extend(self.defer_for_quiescence());
            DiskCleanupOutcome::Deferred(CLEANUP_QUIESCENCE_UNPROVEN.to_owned())
        };
        if !self.apply(DiskLifecycleEvent::CleanupCompleted {
            root: DiskRootId::Delivery,
            outcome,
        }) {
            return Err("disk lifecycle rejected delivery cleanup completion".into());
        }
        Ok(errors)
    }
}
