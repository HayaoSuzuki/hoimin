"""Bounded TLC verification and reproducible ITF oracles for stateful contracts.

The existing POSIX process-tree guard owns termination and resource accounting.
Only an explicit semantic violation counts as a successful negative control.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
FORMAL = ROOT / "formal/quint"
GUARD = ROOT / "formal/HoiminOracle/tools/lean_resource_guard.py"
QUINT = FORMAL / "node_modules/.bin/quint"


@dataclass(frozen=True)
class Model:
    source: str
    main: str
    prefix: str
    mutant: str | None = None
    scenarios: tuple[str, ...] = ()
    scenario_steps: int = 12
    # TLC may omit input-history fields that do not affect transitions or Safety.
    verification_step: str = "step"
    simulation_only: bool = False
    simulation_mutant_step: str | None = None


MODELS = (
    Model(
        "janitor_claim.qnt",
        "JanitorClaim",
        "janitor_claim",
        scenarios=(
            "unixIdentityStep",
            "windowsIdentityStep",
            "unixHandoffStep",
            "windowsHandoffStep",
            "unixFaultStep",
            "windowsFaultStep",
        ),
        simulation_only=True,
        simulation_mutant_step="acceptWrongLeaseStep",
    ),
    Model(
        "janitor_cursor_recovery.qnt",
        "JanitorCursorRecovery",
        "janitor_cursor_recovery",
        scenarios=(
            "recoverStep",
            "interruptedWriteStep",
            "conflictingGenerationStep",
            "overflowStep",
        ),
        simulation_only=True,
        simulation_mutant_step="preferOlderStep",
    ),
    Model(
        "janitor_diagnostics.qnt",
        "JanitorDiagnostics",
        "janitor_diagnostics",
        scenarios=("priorityStep", "issueOnlyStep"),
        simulation_only=True,
        simulation_mutant_step="truncationLostStep",
    ),
    Model(
        "janitor_eligibility.qnt",
        "JanitorEligibility",
        "janitor_eligibility",
        scenarios=(
            "priorityStep",
            "fallbackStep",
            "leaseEvidenceStep",
            "candidateStep",
            "windowsCandidateStep",
        ),
        simulation_only=True,
        simulation_mutant_step="retentionIgnoredStep",
    ),
    Model(
        "janitor_namespace_recovery.qnt",
        "JanitorNamespaceRecovery",
        "janitor_namespace_recovery",
        scenarios=(
            "unmarkedStep",
            "markersStep",
            "payloadStep",
            "fallbackStep",
            "claimFailureStep",
            "sliceFailureStep",
        ),
        simulation_only=True,
        simulation_mutant_step="ignoreStagingAgeStep",
    ),
    Model(
        "janitor_reclaim.qnt",
        "JanitorReclaim",
        "janitor_reclaim",
        scenarios=(
            "acknowledgedStep",
            "partialStep",
            "selectedRootsStep",
            "shellReportStep",
            "deferredReportStep",
        ),
        simulation_only=True,
        simulation_mutant_step="acknowledgementLostStep",
    ),
    Model(
        "janitor_removal.qnt",
        "JanitorRemoval",
        "janitor_removal",
        scenarios=(
            "limitsStep",
            "finalizationStep",
            "replacementStep",
            "consumedReplacementStep",
        ),
        simulation_only=True,
        simulation_mutant_step="removeLeaseEarlyStep",
    ),
    Model(
        "janitor_retry.qnt",
        "JanitorRetry",
        "janitor_retry",
        scenarios=(
            "stalledStep",
            "progressStep",
            "deadlineStep",
            "nextRoundDeadlineStep",
            "filesystemProgressStep",
        ),
        simulation_only=True,
        simulation_mutant_step="stalledRetryStep",
    ),
    Model(
        "janitor_selection.qnt",
        "JanitorSelection",
        "janitor_selection",
        scenarios=(
            "wrapStep",
            "emptyPageStep",
            "eofDeadlineStep",
            "persistDeadlineStep",
            "persistFailureStep",
            "tornPersistStep",
            "syncFailureStep",
            "recoveredCursorStep",
            "capacityStep",
            "namespaceLimitStep",
            "unavailableStep",
            "startupStopsStep",
            "enumerationErrorStep",
            "partialEnumerationStep",
            "partialDeadlineStep",
        ),
        scenario_steps=24,
        simulation_only=True,
        simulation_mutant_step="prematureCursorStep",
    ),
    Model(
        "janitor_startup.qnt",
        "JanitorStartup",
        "janitor_startup",
        scenarios=(
            "publishedStep",
            "cancelledBeforeStep",
            "cancelledAfterStep",
            "timedOutAfterStep",
            "selectionFailureStep",
            "cursorFailureStep",
            "cleanupDeadlineStep",
            "deferredStep",
        ),
        simulation_only=True,
        simulation_mutant_step="publishAfterStopStep",
    ),
    Model(
        "copy_preflight.qnt",
        "CopyPreflight",
        "copy_preflight",
        "CopyPreflightAcceptsWrongCount",
        ("ordinaryStep", "freshRetryStep", "resumeRetryStep", "emptyStep"),
    ),
    Model(
        "worker_grant.qnt",
        "WorkerGrant",
        "worker_grant",
        "WorkerGrantIgnoresReservation",
        (
            "reverseStep",
            "wrongReservationStep",
            "wrongWorkerStep",
            "failureStep",
            "deadlineStep",
        ),
    ),
    Model(
        "session_startup.qnt",
        "SessionStartup",
        "session_startup",
        "SessionStartupSkipsReportAck",
        (
            "disabledStep",
            "resumedStep",
            "fallbackStep",
            "missingFingerprintStep",
            "deadlineLoadStep",
            "failedBeginStep",
        ),
    ),
    Model(
        "session_finish_ack.qnt",
        "SessionFinishAck",
        "session_finish_ack",
        "SessionFinishAckAcceptsMismatch",
        (
            "cleanStep",
            "wrongFlagStep",
            "wrongRunStep",
            "sessionFailureStep",
            "reportFailureStep",
            "freezeStep",
        ),
    ),
    Model(
        "integrity_checkpoint.qnt",
        "IntegrityCheckpointProtocol",
        "integrity_checkpoint",
        "IntegrityCheckpointAcceptsWrongFinal",
        ("bothMismatchStep", "deadlineStep", "invalidFinalStep"),
    ),
    Model(
        "process_result.qnt",
        "ProcessResult",
        "process_result",
        "ProcessResultIgnoresOutputTimeout",
        (
            "outputTimeoutStep",
            "processTimeoutStep",
            "memoryStep",
            "processLimitStep",
            "processLimitOutputTimeoutStep",
            "processCancelledStep",
            "processCancelledOutputTimeoutStep",
            "identitiesStep",
            "cancelPersistStep",
            "cancelFinishStep",
            "processCancelledThenStopStep",
        ),
    ),
    Model(
        "worker_failure.qnt",
        "WorkerFailure",
        "worker_failure",
        "WorkerFailureDropsResult",
        (
            "applyFailureStep",
            "startFailureStep",
            "runFailureStep",
            "finishFailureStep",
            "reportStartFailureStep",
            "reportFinishFailureStep",
        ),
    ),
    Model(
        "mutant_admission.qnt",
        "MutantAdmission",
        "mutant_admission",
        "MutantAdmissionChargesAtStart",
        ("earlyOverflowStep", "exactStep", "realFirstStep"),
    ),
    Model(
        "explicit_stream.qnt",
        "ExplicitStream",
        "explicit_stream",
        "ExplicitStreamReappliesDuplicate",
        ("filteredStep", "partialStep", "workerStep"),
    ),
    Model(
        "analysis_spool.qnt",
        "AnalysisSpool",
        "analysis_spool",
        "AnalysisSpoolReadsTruncation",
        (
            "ordinaryTruncatedStep",
            "explicitTruncatedStep",
            "ordinaryEmptyStep",
            "ordinaryNoSpoolStep",
            "explicitRetryStep",
            "deadlineStep",
        ),
    ),
    Model(
        "verify_budget_gate.qnt",
        "VerifyBudgetGate",
        "verify_budget_gate",
        "VerifyBudgetGateWarnsAtEquality",
        (
            "belowStep",
            "equalStep",
            "aboveStep",
            "cancelWarningStep",
            "deadlineObservationStep",
            "failWarningStep",
        ),
    ),
    Model(
        "analysis_diagnostics.qnt",
        "AnalysisDiagnostics",
        "analysis_diagnostics",
        "AnalysisDiagnosticsBypassesOutput",
        (
            "fifoStep",
            "repeatedStep",
            "truncatedStep",
            "noSpoolStep",
            "cancelStep",
            "failureStep",
        ),
    ),
    Model(
        "baseline_restoration.qnt",
        "BaselineRestoration",
        "baseline_restoration",
        "BaselineRestorationUsesOutput",
        (
            "outputFirstStep",
            "resetFirstStep",
            "rejectionsStep",
            "failureStep",
            "stopStep",
        ),
    ),
    Model(
        "ordered_discovery.qnt",
        "OrderedDiscovery",
        "ordered_discovery",
        "OrderedDiscoveryWrongOrder",
        ("orderedStep", "missingStep"),
    ),
    Model(
        "ordered_drain.qnt",
        "OrderedDrain",
        "ordered_drain",
        "OrderedDrainInventsCandidate",
        (
            "partialStopStep",
            "repeatedIndexedStopStep",
            "indexedFailureStep",
            "trailingFailureStep",
        ),
        scenario_steps=16,
    ),
    Model(
        "reduce_artifact_copy.qnt",
        "ReduceArtifactCopy",
        "reduce_artifact_copy",
        scenarios=("growStep", "shrinkStep", "exactStep", "zeroStep", "mismatchStep"),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="remeasureStep",
    ),
    Model(
        "reduce_confirmation_reserve.qnt",
        "ReduceConfirmationReserve",
        "reduce_confirmation_reserve",
        scenarios=("belowStep", "equalStep", "aboveStep", "wideStep"),
        scenario_steps=2,
        simulation_only=True,
        simulation_mutant_step="narrowedStep",
    ),
    Model(
        "reduce_disk_sample_deadline.qnt",
        "ReduceDiskSampleDeadline",
        "reduce_disk_sample_deadline",
        "ReduceDiskSampleIgnoresPublishedStop",
        scenarios=(
            "heldStep",
            "tiedStep",
            "availableStep",
            "rejectedStep",
            "interruptHeldStep",
            "interruptReplyStep",
            "interruptDeadlineStep",
            "publishedStopStep",
            "publishedInterruptStep",
            "publishedDeadlineStep",
        ),
        scenario_steps=2,
        simulation_mutant_step="stallStep",
    ),
    Model(
        "reduce_dispatch_disk.qnt",
        "ReduceDispatchDisk",
        "reduce_dispatch_disk",
        scenarios=("unchangedStep", "growthStep", "exactOwnedStep", "exactReserveStep"),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="staleSampleStep",
    ),
    Model(
        "output_ring_finalization.qnt",
        "OutputRingFinalization",
        "output_ring_finalization",
        scenarios=("wrappedStep", "alignedStep", "markerBoundaryStep", "emptyStep"),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="stagingCopyStep",
    ),
    Model(
        "reduce_output_publication.qnt",
        "ReduceOutputPublication",
        "reduce_output_publication",
        "ReduceOutputPublicationWaitsAfterStop",
        scenarios=(
            "finishedStep",
            "admissionDeniedStep",
            "collisionStep",
            "postcheckFailedStep",
            "spoolCleanupFailedStep",
            "admissionDeadlineStep",
            "postcopyDeadlineStep",
            "admissionInterruptStep",
            "postcopyInterruptStep",
            "copyFailedStep",
            "lateCollisionStep",
        ),
        scenario_steps=6,
        simulation_mutant_step="keepRejectedStep",
    ),
    Model(
        "reduce_plan_snapshot.qnt",
        "ReducePlanSnapshot",
        "reduce_plan_snapshot",
        scenarios=("replacedStep", "removedStep"),
        scenario_steps=5,
        simulation_only=True,
        simulation_mutant_step="reopenStep",
    ),
    Model(
        "reduce_preparation_capacity.qnt",
        "ReducePreparationCapacity",
        "reduce_preparation_capacity",
        scenarios=(
            "fitsStep",
            "metadataStep",
            "outputStep",
            "growsStep",
            "workerRecheckStep",
            "samplingFailedStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="logicalOnlyStep",
    ),
    Model(
        "reduce_owned_write_budget.qnt",
        "ReduceOwnedWriteBudget",
        "reduce_owned_write_budget",
        scenarios=(
            "fitsStep",
            "reclaimedStep",
            "exactStep",
            "overStep",
            "accumulatesStep",
            "measurementFailedStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="unguardedStep",
    ),
    Model(
        "shared_spool_reservations.qnt",
        "SharedSpoolReservations",
        "shared_spool_reservations",
        scenarios=(
            "pendingStep",
            "abandonedStep",
            "flushedStep",
            "visibleWithoutAckStep",
            "unusedOwnedStep",
            "unusedFilesystemStep",
            "sameFilesystemStep",
            "differentFilesystemStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="forgetPendingStep",
    ),
    Model(
        "disk_write_claims.qnt",
        "DiskWriteClaims",
        "disk_write_claims",
        scenarios=(
            "sharedDestinationStep",
            "multipleCancellationsStep",
            "visibilityBeforeCompletionStep",
        ),
        scenario_steps=16,
        simulation_only=True,
        simulation_mutant_step="forgetOtherClaimsStep",
    ),
    Model(
        "reduce_output_copy_stop.qnt",
        "ReduceOutputCopyStop",
        "reduce_output_copy_stop",
        scenarios=("deadlineRetainedStep", "interruptWithinGraceStep", "interruptRetainedStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="reportWithPendingCopyStep",
    ),
    Model(
        "reduce_trial_preparation.qnt",
        "ReduceTrialPreparation",
        "reduce_trial_preparation",
        scenarios=("deadlineRetainedStep", "interruptWithinGraceStep", "interruptRetainedStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="prematureCleanupStep",
    ),
    Model(
        "reduce_spool_write_budget.qnt",
        "ReduceSpoolWriteBudget",
        "reduce_spool_write_budget",
        scenarios=(
            "partialWrapStep",
            "fullRingStep",
            "oversizedStep",
            "ownedBoundaryStep",
            "reserveBoundaryStep",
            "measurementFailedStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="unguardedGrowthStep",
    ),
    Model(
        "reduce_worker_write_reserve.qnt",
        "ReduceWorkerWriteReserve",
        "reduce_worker_write_reserve",
        scenarios=(
            "restoreStep",
            "editStep",
            "mutationStep",
            "reclaimedStep",
            "dispatchDeniedStep",
            "measurementFailedStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="unguardedWriteStep",
    ),
    Model(
        "workspace_compare_length.qnt",
        "WorkspaceCompareLength",
        "workspace_compare_length",
        scenarios=("matchingStep", "differentStep", "grewStep", "shrankStep"),
        scenario_steps=2,
        simulation_only=True,
        simulation_mutant_step="unboundedTargetStep",
    ),
    Model(
        "workspace_snapshot_length.qnt",
        "WorkspaceSnapshotLength",
        "workspace_snapshot_length",
        scenarios=(
            "exactStep",
            "grewBeforeOpenStep",
            "shrankBeforeOpenStep",
            "grewAfterOpenStep",
            "shrankAfterOpenStep",
        ),
        scenario_steps=3,
        simulation_only=True,
        simulation_mutant_step="unboundedReadStep",
    ),
    Model(
        "cleanup_ready_capacity.qnt",
        "CleanupReadyCapacity",
        "cleanup_ready_capacity",
        scenarios=("fullWorkspaceStep", "startupBoundaryStep", "unprovenStep", "replacementStep"),
        scenario_steps=3,
        simulation_mutant_step="lateAllocationStep",
    ),
    Model(
        "shell_root_marker_budget.qnt",
        "ShellRootMarkerBudget",
        "shell_root_marker_budget",
        scenarios=("admittedStep", "singleRootOnlyStep", "reserveBoundaryStep", "deliveryFailureStep"),
        scenario_steps=4,
        simulation_mutant_step="executionOnlyBudgetStep",
    ),
    Model(
        "shell_workspace_copy_capacity.qnt",
        "ShellWorkspaceCopyCapacity",
        "shell_workspace_copy_capacity",
        scenarios=(
            "fitsStep",
            "deliveryBoundaryStep",
            "lateRejectsFirstStep",
            "pendingBlocksSecondStep",
            "zeroByteCopyStep",
        ),
        scenario_steps=5,
        simulation_mutant_step="ignoresPendingStep",
    ),
    Model(
        "candidate_spool_capacity.qnt",
        "CandidateSpoolCapacity",
        "candidate_spool_capacity",
        scenarios=(
            "fitsStep",
            "ownedBoundaryStep",
            "firstRecordBoundaryStep",
            "filesystemBoundaryStep",
            "invalidSequenceStep",
        ),
        scenario_steps=4,
        simulation_mutant_step="writeBeforeAdmissionStep",
    ),
    Model(
        "shell_worker_write_capacity.qnt",
        "ShellWorkerWriteCapacity",
        "shell_worker_write_capacity",
        scenarios=("bothFitStep", "pendingBlocksSecondStep", "firstRefusedStep", "partialWriteStep"),
        scenario_steps=5,
        simulation_mutant_step="ignoresOutstandingStep",
    ),
    Model(
        "projected_disk_stop.qnt",
        "ProjectedDiskStop",
        "projected_disk_stop",
        scenarios=("ownedStep", "reserveStep", "sampledPrimaryStep", "projectionPrimaryStep", "ordinaryStep"),
        scenario_steps=4,
        simulation_mutant_step="losesRefusalStep",
    ),
    Model(
        "cleanup_disk_stop.qnt",
        "CleanupDiskStop",
        "cleanup_disk_stop",
        scenarios=("onTimeStep", "existingPrimaryStep", "afterReportStep", "samplingFailedStep", "healthyStep"),
        scenario_steps=5,
        simulation_mutant_step="discardsCleanupSampleStep",
    ),
    Model(
        "final_disk_sample.qnt",
        "FinalDiskSample",
        "final_disk_sample",
        scenarios=("healthyStep", "lateReserveStep", "preservesEarlierStep", "unjoinedStep"),
        scenario_steps=6,
        simulation_mutant_step="missesLateReserveStep",
    ),
    Model(
        "session_worker_close.qnt",
        "SessionWorkerClose",
        "session_worker_close",
        scenarios=("owningRunStep", "noOwnedRunStep"),
        scenario_steps=6,
        simulation_mutant_step="trustsWeakExpiryStep",
    ),
    Model(
        "cleanup_measurement_evidence.qnt",
        "CleanupMeasurementEvidence",
        "cleanup_measurement_evidence",
        scenarios=("recoversStep", "errorOnlyStep", "existingErrorStep", "projectedStep", "twoMeasurementsStep"),
        scenario_steps=4,
        simulation_mutant_step="losesMeasurementStep",
    ),
    Model(
        "cleanup_thread_admission.qnt",
        "CleanupThreadAdmission",
        "cleanup_thread_admission",
        scenarios=("beforeCutoffStep", "expiredBeforeSpawnStep", "expiredInQueueStep", "cancelledInQueueStep"),
        scenario_steps=4,
        simulation_mutant_step="startsAfterCutoffStep",
    ),
    Model(
        "process_close_cutoff.qnt",
        "ProcessCloseCutoff",
        "process_close_cutoff",
        "ProcessCloseWithoutCutoff",
        scenarios=("fundedStep", "expiredOnEntryStep", "expiredInQueueStep", "cancelledStep", "priorFailureStep"),
        scenario_steps=4,
    ),
    Model(
        "process_close_retry.qnt",
        "ProcessCloseRetry",
        "process_close_retry",
        "ProcessCloseForgetsRunningAttempt",
    ),
    Model(
        "process_probe_cutoff.qnt",
        "ProcessProbeCutoff",
        "process_probe_cutoff",
        "ProcessProbeIgnoresQueueExpiry",
        scenarios=(
            "absenceStep", "presentStep", "fundedErrorStep", "expiredQueueStep",
            "expiredRunningStep", "expiredReplyStep", "expiredRetryStep",
        ),
        scenario_steps=12,
        simulation_mutant_step="forgetRunningOwnerStep",
    ),
    Model(
        "process_output_admission.qnt",
        "ProcessOutputAdmission",
        "process_output_admission",
        scenarios=(
            "lostAtCutoffStep", "lostToPipeStep", "simultaneousStep", "duplicateStep",
            "ordinaryTimeoutStep", "ordinaryErrorsStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "process_spool_failure.qnt",
        "ProcessSpoolFailure",
        "process_spool_failure",
        scenarios=(
            "expiredCollectorStep", "priorPipeErrorStep", "priorJoinErrorStep",
            "duplicateCollectorErrorStep", "ordinaryTimeoutStep", "refusedAdmissionStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "process_termination_recovery.qnt",
        "ProcessTerminationRecovery",
        "process_termination_recovery",
        "ProcessTerminationDiscardsRecoveryProof",
        scenarios=(
            "verifiedStep", "rootFailedStep", "groupPresentStep", "probeFailedStep",
            "disposalFailedStep",
        ),
        scenario_steps=6,
    ),
    Model(
        "process_root_wait.qnt",
        "ProcessRootWait",
        "process_root_wait",
        "ProcessRootWaitLosesReap",
        scenarios=(
            "firstReapedStep", "firstFailedStep", "failedKillThenReapedStep",
            "failedKillThenWaitErrorStep", "secondExpiredStep",
        ),
        scenario_steps=5,
    ),
    Model(
        "process_unattached_reap.qnt",
        "ProcessUnattachedReap",
        "process_unattached_reap",
        "ProcessUnattachedSkipsWait",
        scenarios=(
            "reapedStep", "failedSignalReapedStep", "failedSignalWaitErrorStep",
            "failedSignalTimeoutStep", "disposalFailureStep",
        ),
        scenario_steps=5,
    ),
    Model(
        "process_attachment_cleanup.qnt",
        "ProcessAttachmentCleanup",
        "process_attachment_cleanup",
        "ProcessAttachmentTrustsDisposal",
        scenarios=(
            "verifiedStep", "cleanupFailedStep", "supervisorActiveStep",
            "rootUnprovenStep", "disposalFailedStep",
        ),
        scenario_steps=4,
    ),
    Model(
        "process_reaped_retry.qnt",
        "ProcessReapedRetry",
        "process_reaped_retry",
        "ProcessReapedRetryLosesEvidence",
        scenarios=(
            "retryClearedStep", "evidenceAfterRetryErrorStep", "stillPresentStep",
            "bothFailuresStep", "probeFailedStep",
        ),
        scenario_steps=4,
    ),
    Model(
        "windows_job_notifications.qnt",
        "WindowsJobNotifications",
        "windows_job_notifications",
        scenarios=(
            "emptyStep",
            "processStep",
            "memoryStep",
            "reorderedStep",
            "errorFirstStep",
            "errorAfterProcessStep",
            "errorAfterMemoryStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_job_accounting.qnt",
        "WindowsJobAccounting",
        "windows_job_accounting",
        scenarios=(
            "registryEmptyStep",
            "cleanupEmptyStep",
            "liveStep",
            "boundaryStep",
            "shortStep",
            "unwrittenStep",
            "excessStep",
            "failureStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_run_close.qnt",
        "WindowsRunClose",
        "windows_run_close",
        scenarios=(
            "failAndRetryStep",
            "idempotentStep",
            "preparedBeforeCloseStep",
            "repeatedFailureStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_root_job_termination.qnt",
        "WindowsRootJobTermination",
        "windows_root_job_termination",
        scenarios=(
            "failedRequestRetryStep",
            "failedQueryRetryStep",
            "freshCountStep",
            "refreshStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="prematureQuiescenceStep",
    ),
    Model(
        "windows_job_notification_drain.qnt",
        "WindowsJobNotificationDrain",
        "windows_job_notification_drain",
        scenarios=(
            "busyRegistryStep",
            "busyAdmissionStep",
            "busyRootStep",
            "zeroBudgetStep",
            "emptyAtLimitStep",
            "errorAtLimitStep",
            "errorBeyondLimitStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_root_exit_registry.qnt",
        "WindowsRootExitRegistry",
        "windows_root_exit_registry",
        scenarios=(
            "earlyExitStep",
            "recycledPidStep",
            "probeFailureStep",
            "oldestFirstStep",
            "emptyProofStep",
        ),
        scenario_steps=9,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_root_registry_sweep.qnt",
        "WindowsRootRegistrySweep",
        "windows_root_registry_sweep",
        scenarios=("missingNoticeStep", "failedProbeStep", "appendDuringRoundStep", "removalsStep"),
        scenario_steps=13,
        simulation_only=True,
        simulation_mutant_step="packetOnlyStep",
    ),
    Model(
        "windows_root_exit_barrier.qnt",
        "WindowsRootExitBarrier",
        "windows_root_exit_barrier",
        scenarios=(
            "knownExitStep",
            "initialErrorStep",
            "initialErrorSignaledStep",
            "initialErrorProbeFailedStep",
            "initialErrorMissingHandleStep",
            "missingHandleStep",
            "failedWaitExitStep",
            "bothErrorsStep",
            "signaledStep",
            "exitThenErrorStep",
            "finalErrorStep",
            "timeoutStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_root_startup.qnt",
        "WindowsRootStartup",
        "windows_root_startup",
        scenarios=(
            "attachedStep",
            "runFailedStep",
            "nestedFailedStep",
            "bothFailedStep",
            "exitHandleFailedStep",
            "apiFailedStep",
            "alreadyRunnableStep",
            "stillSuspendedStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_thread_owner.qnt",
        "WindowsThreadOwner",
        "windows_thread_owner",
        scenarios=(
            "ownedStep",
            "foreignStep",
            "ownerErrorStep",
            "openErrorStep",
            "resumeErrorStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "windows_thread_snapshot.qnt",
        "WindowsThreadSnapshot",
        "windows_thread_snapshot",
        scenarios=(
            "foundStep",
            "absentStep",
            "emptyStep",
            "firstErrorStep",
            "tailErrorStep",
            "shortMatchStep",
            "shortForeignStep",
            "multipleStep",
            "candidateErrorStep",
            "candidateShortStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "process_wait_authority.qnt",
        "ProcessWaitAuthority",
        "process_wait_authority",
        "ProcessWaitRetriesLostRoot",
        scenarios=(
            "externalReapStep", "ownReapStep", "otherErrorStep",
            "dropLiveStep", "dropMissingStep", "dropUnknownStep",
        ),
        scenario_steps=4,
    ),
    Model(
        "process_group_fallback.qnt",
        "ProcessGroupFallback",
        "process_group_fallback",
        "ProcessGroupFallbackSignalsFromSupervisor",
        scenarios=(
            "liveGroupStep", "lostGroupStep", "unknownGroupStep", "unattachedStep",
            "rootAlreadySignalledStep",
        ),
        scenario_steps=4,
    ),
    Model(
        "process_group_dispatch.qnt",
        "ProcessGroupDispatch",
        "process_group_dispatch",
        "ProcessGroupDispatchTrustsQueue",
        scenarios=("ownedStep", "reapedWhileQueuedStep", "releasedWhileQueuedStep"),
        scenario_steps=4,
    ),
    Model(
        "process_reap_signal_order.qnt",
        "ProcessReapSignalOrder",
        "process_reap_signal_order",
        "ProcessReapSignalOrderUnguarded",
        scenarios=("pendingStep", "retryableStep", "reapedStep", "unwaitableStep", "signalThenReapStep"),
        scenario_steps=4,
    ),
    Model(
        "process_ownership_interrupts.qnt",
        "ProcessOwnershipInterrupts",
        "process_ownership_interrupts",
        "ProcessOwnershipInterruptsUnbounded",
        scenarios=("interruptedStep", "thenSentStep", "thenMissingStep", "thenFailedStep", "thenReleasedStep"),
        scenario_steps=10,
    ),
    Model(
        "cgroup_group_handle.qnt",
        "CgroupGroupHandle",
        "cgroup_group_handle",
        "CgroupGroupHandleUsesNumber",
        scenarios=(
            "stableHandleStep", "missingHandleStep", "migratedStep", "revokedStep",
            "unsupportedStep", "deniedStep",
        ),
        scenario_steps=6,
        simulation_mutant_step="legacyAbortStep",
    ),
    Model(
        "git_root_reap.qnt",
        "GitRootReap",
        "git_root_reap",
        "GitRootReapRetriesLostChild",
        scenarios=("captureLostStep", "signalLostStep", "waitLostStep", "transientStep", "reapedStep"),
        scenario_steps=5,
    ),
    Model(
        "cgroup_launcher_resume.qnt",
        "CgroupLauncherResume",
        "cgroup_launcher_resume",
        "CgroupLauncherResumeUsesNumber",
        scenarios=(
            "pinnedStep", "pinnedFailureStep", "noDescriptorLostStep",
            "noDescriptorStoppedStep", "lostBeforeAssignmentStep",
        ),
        scenario_steps=5,
    ),
    Model(
        "cgroup_launcher_stop_check.qnt",
        "CgroupLauncherStopCheck",
        "cgroup_launcher_stop_check",
        "CgroupLauncherStopCheckRejectsInterrupt",
        scenarios=("interruptedWaitStep", "interruptedRecheckStep", "recheckRunningStep",
                   "lostAfterInterruptStep", "repeatedInterruptStep", "runningBeforeStoppedStep"),
        scenario_steps=5,
    ),
    Model(
        "cgroup_launcher_pidfd_wait.qnt",
        "CgroupLauncherPidfdWait",
        "cgroup_launcher_pidfd_wait",
        "CgroupLauncherPidfdWaitUsesNumber",
        scenarios=("pinnedStep", "lostStep", "interruptedStep", "legacyStep", "lostBeforeLegacyStep",
                   "lostAfterLegacyStep", "noDescriptorStep"),
        scenario_steps=2,
    ),
    Model(
        "cgroup_probe_cleanup.qnt",
        "CgroupProbeCleanup",
        "cgroup_probe_cleanup",
        "CgroupProbeCleanupRetainsLostChild",
        scenarios=("unwaitableStep", "recoverPathsStep", "runningDescriptorStep"),
        scenario_steps=3,
    ),
    Model(
        "cgroup_probe_reap_wait.qnt",
        "CgroupProbeReapWait",
        "cgroup_probe_reap_wait",
        scenarios=("readyStep", "descriptorTimeoutStep", "fallbackStep", "shortPauseStep",
                   "signalFailureStep", "waitFailureStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_termination_admission.qnt",
        "CgroupTerminationAdmission",
        "cgroup_termination_admission",
        scenarios=("subtreeStep", "descriptorStep", "missingStep", "goneStep", "deniedStep",
                   "migrationFailureStep", "cleanupPendingStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_delegated_parent.qnt",
        "CgroupDelegatedParent",
        "cgroup_delegated_parent",
        "CgroupDelegatedParentChoosesDistant",
        scenarios=("defaultStep", "directStep", "distantStep", "outsideMountStep"),
        scenario_steps=2,
    ),
    Model(
        "cgroup_controller_setup.qnt",
        "CgroupControllerSetup",
        "cgroup_controller_setup",
        scenarios=("alreadyEnabledStep", "lostBeforeVerifyStep", "repairStep", "persistentStep",
                   "unavailableStep", "writeFailedStep", "verifyFailedStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_directory_removal.qnt",
        "CgroupDirectoryRemoval",
        "cgroup_directory_removal",
        "CgroupDirectoryRemovalIgnoresMissing",
        scenarios=("vanishedStep", "missingFileStep", "membersStep", "existenceErrorStep"),
        scenario_steps=3,
    ),
    Model(
        "cgroup_population_deadline.qnt",
        "CgroupPopulationDeadline",
        "cgroup_population_deadline",
        scenarios=("expiredKernelStep", "expiredEnumerateStep", "expiredMemberStep",
                   "shortPauseStep", "fullPauseStep", "retryStep"),
        scenario_steps=5,
        simulation_only=True,
        simulation_mutant_step="legacyExpiryStep",
    ),
    Model(
        "cgroup_member_sweep.qnt",
        "CgroupMemberSweep",
        "cgroup_member_sweep",
        scenarios=("deniedStep", "unreadableStep", "firstFailureStep", "timeoutStep",
                   "timeoutAloneStep", "cleanStep"),
        scenario_steps=8,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_kernel_kill_deadline.qnt",
        "CgroupKernelKillDeadline",
        "cgroup_kernel_kill_deadline",
        scenarios=(
            "beforeOpenStep",
            "afterOpenStep",
            "afterInterruptStep",
            "retriedStep",
            "openFailedStep",
            "writeFailedStep",
            "zeroWriteStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_group_deadline.qnt",
        "CgroupGroupDeadline",
        "cgroup_group_deadline",
        scenarios=("beforeMembershipStep", "afterMembershipStep", "afterAuthorityStep", "completeStep", "revokedStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_member_deadline.qnt",
        "CgroupMemberDeadline",
        "cgroup_member_deadline",
        scenarios=("afterOpenStep", "afterReadStep", "completeStep", "absentStep"),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "process_ownership_deadline.qnt",
        "ProcessOwnershipDeadline",
        "process_ownership_deadline",
        scenarios=(
            "beforeProbeStep",
            "afterInterruptStep",
            "retryStep",
            "releasedStep",
            "missingStep",
            "exhaustedStep",
        ),
        scenario_steps=11,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_control_file_deadline.qnt",
        "CgroupControlFileDeadline",
        "cgroup_control_file_deadline",
        scenarios=(
            "afterOpenStep",
            "beforeEofStep",
            "afterInterruptStep",
            "afterMissingStep",
            "existingStep",
            "removedStep",
            "probeFailedStep",
            "completeStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_membership_read_deadline.qnt",
        "CgroupMembershipReadDeadline",
        "cgroup_membership_read_deadline",
        scenarios=(
            "beforeReadStep",
            "afterChunkStep",
            "afterInterruptStep",
            "beforeEofStep",
            "completeStep",
            "afterInvalidStep",
            "readFailureStep",
        ),
        scenario_steps=7,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_membership_stream.qnt",
        "CgroupMembershipStream",
        "cgroup_membership_stream",
        scenarios=(
            "splitStep",
            "badSuffixStep",
            "overflowStep",
            "readFailureStep",
            "eofStep",
            "absentStep",
            "signOnlyStep",
        ),
        scenario_steps=9,
        simulation_only=True,
        simulation_mutant_step="earlyStep",
    ),
    Model(
        "cgroup_directory_entry.qnt",
        "CgroupDirectoryEntry",
        "cgroup_directory_entry",
        scenarios=(
            "directoryStep",
            "otherStep",
            "symlinkStep",
            "absentStep",
            "presentStep",
            "probeFailedStep",
            "beforeTypeStep",
            "beforeProbeStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_member_traversal.qnt",
        "CgroupMemberTraversal",
        "cgroup_member_traversal",
        scenarios=("completeStep", "beforeRootStep", "afterRootStep", "invalidEntryStep"),
        scenario_steps=10,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_subtree_removal.qnt",
        "CgroupSubtreeRemoval",
        "cgroup_subtree_removal",
        scenarios=("completeStep", "childFailureStep", "twoFailuresStep", "retryStep"),
        scenario_steps=8,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_scan_confirmation.qnt",
        "CgroupScanConfirmation",
        "cgroup_scan_confirmation",
        scenarios=("emptyStep", "populatedStep", "unknownStep", "expiredStep", "cleanStep"),
        scenario_steps=5,
        simulation_only=True,
        simulation_mutant_step="legacyStep",
    ),
    Model(
        "cgroup_threaded_cleanup.qnt",
        "CgroupThreadedCleanup",
        "cgroup_threaded_cleanup",
        "CgroupThreadedCleanupReadsEveryMember",
        scenarios=("kernelStep", "fallbackStep", "threadedRootStep", "populatedStep", "unreadableStep"),
        scenario_steps=2,
    ),
    Model(
        "cgroup_root_accounting.qnt",
        "CgroupRootAccounting",
        "cgroup_root_accounting",
        "CgroupRootAccountingReadsSibling",
        scenarios=("siblingMemoryStep", "siblingProcessesStep", "ownFaultStep", "inactiveCachedStep", "bothStep"),
        scenario_steps=4,
    ),
    Model(
        "cgroup_close_accounting.qnt",
        "CgroupCloseAccounting",
        "cgroup_close_accounting",
        "CgroupCloseAccountingStopsOnFault",
        scenarios=("faultBeforeMemoryStep", "processesBeforeFaultStep", "inactiveFaultStep"),
        scenario_steps=3,
    ),
    Model(
        "cgroup_event_mount.qnt",
        "CgroupEventMount",
        "cgroup_event_mount",
        "CgroupEventMountIgnoresLocalOptions",
        scenarios=("hierarchicalStep", "localMemoryStep", "localPidsStep", "bothLocalStep"),
        scenario_steps=3,
    ),
    Model(
        "cgroup_terminal_counters.qnt",
        "CgroupTerminalCounters",
        "cgroup_terminal_counters",
        "CgroupTerminalCountersDefaultInvalid",
        scenarios=("zeroStep", "positiveStep", "memoryMissingStep", "processesMissingStep",
                   "memoryDuplicateStep", "processesDuplicateStep"),
        scenario_steps=2,
    ),
    Model(
        "disk_monitor_join.qnt",
        "DiskMonitorJoin",
        "disk_monitor_join",
        "DiskMonitorRefusesPendingRetry",
        scenarios=("retryJoinedStep", "retryFailedStep", "retryExpiredStep"),
        scenario_steps=5,
    ),
    Model(
        "disk_monitor_queue.qnt",
        "DiskMonitorQueue",
        "disk_monitor_queue",
        scenarios=("cancelQueuedStep", "cancelActiveStep", "requestAfterStopStep"),
        scenario_steps=10,
        simulation_only=True,
        simulation_mutant_step="scanCanceledStep",
    ),
    Model(
        "process_owned_drain.qnt",
        "ProcessOwnedDrain",
        "process_owned_drain",
        "ProcessDrainForgetsSetup",
        scenarios=("queuedStep", "preparingStep"),
        scenario_steps=7,
    ),
    Model(
        "process_spawn_cutoff.qnt",
        "ProcessSpawnCutoff",
        "process_spawn_cutoff",
        "ProcessSpawnIgnoresDeadline",
        scenarios=("fundedStep", "expiredAtEntryStep", "expiresInSetupStep", "cancelledAtCutoffStep"),
        scenario_steps=4,
    ),
    Model(
        "execution_disk_sample.qnt",
        "ExecutionDiskSample",
        "execution_disk_sample",
        scenarios=(
            "heldDispatchCancelStep",
            "heldCompletionCancelStep",
            "completionDeadlineStep",
            "dispatchInterruptStep",
            "signalFailureStep",
            "healthyStep",
            "diskStopStep",
        ),
        scenario_steps=3,
        simulation_mutant_step="waitsAfterStopStep",
    ),
    Model(
        "reduce_root_marker_budget.qnt",
        "ReduceRootMarkerBudget",
        "reduce_root_marker_budget",
        scenarios=(
            "admittedStep",
            "ownedBoundaryStep",
            "reserveBoundaryStep",
            "measurementFailedStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="missingNewlinesStep",
    ),
    Model(
        "reduce_copy_reserve.qnt",
        "ReduceCopyReserve",
        "reduce_copy_reserve",
        scenarios=(
            "admittedStep",
            "snapshotBoundaryStep",
            "emptyAtReserveStep",
            "grewStep",
            "workerBoundaryStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="staleWorkerStep",
    ),
    Model(
        "reduce_preflight_failure.qnt",
        "ReducePreflightFailure",
        "reduce_preflight_failure",
        scenarios=(
            "ownedStep",
            "ownedRefusedStep",
            "copyStep",
            "copyRefusedStep",
            "ioStep",
        ),
        scenario_steps=3,
        simulation_only=True,
        simulation_mutant_step="collapsesLimitStep",
    ),
    Model(
        "reduce_artifact_capacity.qnt",
        "ReduceArtifactCapacity",
        "reduce_artifact_capacity",
        scenarios=(
            "headroomStep",
            "exactOwnedStep",
            "exactReserveStep",
            "ownedOverflowStep",
            "reserveOverflowStep",
            "missingStep",
        ),
        scenario_steps=2,
        simulation_only=True,
        simulation_mutant_step="inclusiveStep",
    ),
    Model(
        "reduce_trial_certification.qnt",
        "ReduceTrialCertification",
        "reduce_trial_certification",
        scenarios=("beforeStep", "equalStep", "afterStep", "rejectedStep"),
        scenario_steps=2,
        simulation_only=True,
        simulation_mutant_step="falseCertificationStep",
    ),
    Model(
        "reduce_final_integrity.qnt",
        "ReduceFinalIntegrity",
        "reduce_final_integrity",
        scenarios=("verifiedAfterStopStep", "changedAfterStopStep", "expiryStep", "interruptStep", "preservePriorStep"),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="unverifiedDiffStep",
    ),
    Model(
        "reduce_final_artifact_staging.qnt",
        "ReduceFinalArtifactStaging",
        "reduce_final_artifact_staging",
        scenarios=("deadlineStep", "interruptStep", "keepsPriorStep", "completedStep"),
        scenario_steps=5,
        simulation_only=True,
        simulation_mutant_step="latePublicationStep",
    ),
    Model(
        "reduce_final_artifacts.qnt",
        "ReduceFinalArtifacts",
        "reduce_final_artifacts",
        scenarios=(
            "completeStep",
            "baselineCollisionStep",
            "interruptedDiffCollisionStep",
            "bothCollideStep",
            "timedOutRollbackStep",
            "failedRollbackStep",
            "reportErrorStep",
        ),
        scenario_steps=4,
        simulation_only=True,
        simulation_mutant_step="replacesStopStep",
    ),
    Model(
        "reduce_setup_report.qnt",
        "ReduceSetupReport",
        "reduce_setup_report",
        scenarios=(
            "absentStep",
            "retainedStep",
            "retainedRefusedStep",
            "unmeasuredStep",
            "refusedStep",
            "existingStep",
            "rollbackStep",
            "expiredBeforeAdmissionStep",
            "expiredWritingStep",
            "interruptWritingStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="unsafeReportStep",
    ),
    Model(
        "reduce_shutdown_cleanup.qnt",
        "ReduceShutdownCleanup",
        "reduce_shutdown_cleanup",
        "ReduceShutdownEarlyRemoval",
        scenarios=(
            "quiescentStep",
            "reapUnprovenStep",
            "outputUnprovenStep",
            "backendFailedStep",
            "heldMonitorStep",
            "expiredStep",
        ),
        scenario_steps=3,
        simulation_mutant_step="prematureReadyStep",
    ),
    Model(
        "reduce_finalization_stop.qnt",
        "ReduceFinalizationStop",
        "reduce_finalization_stop",
        scenarios=(
            "capacityAndDrainStep",
            "cancelAndCleanupStep",
            "firstDrainStep",
            "firstCleanupStep",
            "bothFailStep",
            "successStep",
        ),
        simulation_mutant_step="losesStopStep",
    ),
    Model(
        "reduce_workspace_preparation.qnt",
        "ReduceWorkspacePreparation",
        "reduce_workspace_preparation",
        scenarios=(
            "acceptStep",
            "graceStep",
            "retainedStep",
            "interruptGraceStep",
            "interruptRetainedStep",
            "interruptBeforeSetupStep",
            "monitorGraceStep",
            "monitorRetainedStep",
            "monitorInterruptedStep",
        ),
        scenario_steps=6,
        simulation_only=True,
        simulation_mutant_step="prematureReadyStep",
    ),
    Model(
        "resume_candidate.qnt",
        "ResumeCandidate",
        "resume_candidate",
        "ResumeCandidateRerunsCached",
        (
            "reuseStep",
            "rerunStep",
            "cancelledLookupStep",
            "cancelledStartStep",
            "cancelledFinishStep",
            "failedStartStep",
            "failedFinishStep",
            "reportIoStep",
        ),
    ),
    Model(
        "disk_observation.qnt",
        "DiskObservation",
        "disk_observation",
        "DiskObservationReplace",
        ("priorityStep", "duplicateStep", "failureStep"),
    ),
    Model(
        "workers.qnt",
        "Workers",
        "workers",
        scenarios=(
            "reverseStep",
            "completedStopStep",
            "startStopStep",
            "runningStopStep",
            "timeoutStep",
            "timeoutStopStep",
        ),
        scenario_steps=24,
    ),
    Model(
        "workers.qnt",
        "WorkersSession",
        "workers_session",
        "WorkersDoubleCount",
        (
            "reverseStep",
            "completedStopStep",
            "startStopStep",
            "runningStopStep",
            "timeoutStep",
            "timeoutStopStep",
        ),
        scenario_steps=24,
    ),
    Model(
        "stop.qnt",
        "StopEarly",
        "stop_early",
        scenarios=(
            "cleanStep",
            "diskStep",
            "failureStep",
            "terminalStep",
            "finalFailureStep",
        ),
    ),
    Model(
        "stop.qnt",
        "StopCopy",
        "stop_copy",
        "StopReopensCleanup",
        scenarios=(
            "cleanStep",
            "diskStep",
            "failureStep",
            "terminalStep",
            "finalFailureStep",
            "cleanupCancelStep",
        ),
    ),
    Model(
        "stop.qnt",
        "StopSession",
        "stop_session",
        "StopPrematureSession",
        (
            "cleanStep",
            "diskStep",
            "failureStep",
            "terminalStep",
            "finalFailureStep",
            "reserveEvidenceStep",
            "measurementEvidenceStep",
            "diagnosticEvidenceStep",
            "cleanupDiskStep",
        ),
    ),
    Model("session.qnt", "Session", "session", "SessionOverwrite", ("recoveryStep",)),
    Model(
        "session_selection.qnt",
        "SessionSelection",
        "session_selection",
        "SessionSelectionOldest",
        ("latestStep", "fallbackStep", "freshPriorityStep"),
    ),
    Model(
        "session_ownership.qnt",
        "SessionOwnership",
        "session_ownership",
        "SessionOwnershipShared",
        ("handoffStep",),
    ),
    Model("budget.qnt", "Budget", "trace", "BudgetOverdraft"),
    Model("budget.qnt", "BudgetExtended", "extended"),
    Model(
        "report.qnt",
        "Report",
        "report",
        "ReportEarlyFinish",
        ("interleavedStep", "gappedStep"),
    ),
    Model(
        "completion.qnt",
        "Completion",
        "completion",
        "CompletionResurrectRetired",
        ("gapStep", "wrongKindStep", "cleanupStep"),
    ),
    Model(
        "disk.qnt",
        "DiskLifecycle",
        "disk",
        "DiskBadDelivery",
        ("cleanStep", "deferredStep", "processEvidenceStep", "cleanupDiagnosticStep"),
        verification_step="verifyStep",
    ),
    Model(
        "disk.qnt",
        "DiskExecutionOnly",
        "disk_execution",
        scenarios=("cleanStep",),
        verification_step="verifyStep",
    ),
    Model(
        "disk.qnt",
        "DiskNoRoots",
        "disk_empty",
        scenarios=("cleanStep",),
        verification_step="verifyStep",
    ),
    Model(
        "ownership.qnt",
        "Ownership",
        "ownership",
        "OwnershipConflict",
        ("reacquireStep",),
    ),
    Model(
        "finalization.qnt",
        "Finalization",
        "finalization",
        "FinalizationUnjoined",
        (
            "cleanStep",
            "refusedStep",
            "unjoinedStep",
            "availableStep",
            "pairedAvailableStep",
            "missingAvailableStep",
        ),
    ),
)


def validate_result(code: int, output: str, *, counterexample: bool) -> None:
    if counterexample:
        if code != 1 or "[violation]" not in output or "counterexample" not in output:
            msg = f"Expected a semantic counterexample, got exit {code}:\n{output}"
            raise RuntimeError(msg)
    elif code != 0:
        msg = f"Quint verification failed with exit {code}:\n{output}"
        raise RuntimeError(msg)


def guarded(arguments: list[str], directory: Path, name: str) -> tuple[int, str]:
    env = {**os.environ, "NO_COLOR": "1", "JAVA_TOOL_OPTIONS": "-Xmx1G"}
    result = subprocess.run(  # noqa: S603 -- repository-owned executable and argv, no shell
        [
            sys.executable,
            str(GUARD),
            "--timeout-seconds",
            "20",
            "--rss-limit-mib",
            "2048",
            "--sample-ms",
            "50",
            "--stats",
            str(directory / f"{name}.stats.json"),
            "--",
            str(QUINT),
            *arguments,
        ],
        cwd=directory,
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=25,
    )
    output = result.stdout + result.stderr
    (directory / f"{name}.log").write_text(output, encoding="utf-8")
    print(output, end="")  # noqa: T201 -- developer command diagnostics
    return result.returncode, output


def canonical_trace(path: Path) -> str:
    """Remove generator timestamps/absolute paths, preserving all expected states."""
    trace = json.loads(path.read_text(encoding="utf-8"))
    trace["#meta"] = {"format": "ITF", "status": trace["#meta"]["status"]}
    return json.dumps(trace, sort_keys=True, indent=2) + "\n"


def check_simulation_mutant(
    specification: Model, build: Path, model: str, step: str
) -> None:
    code, output = guarded(
        [
            "run",
            model,
            "--backend=typescript",
            f"--main={specification.main}",
            f"--step={step}",
            "--invariant=Safety",
            f"--max-steps={specification.scenario_steps}",
            "--max-samples=1",
            "--seed=1172",
            "--verbosity=1",
        ],
        build,
        f"{specification.main}-{step}-simulation",
    )
    if (
        code != 1
        or "[violation]" not in output
        or "error: Invariant violated" not in output
    ):
        msg = f"Expected a semantic simulation violation, got exit {code}:\n{output}"
        raise RuntimeError(msg)


def verify_model(
    specification: Model, build: Path, *, update: bool, simulate_only: bool
) -> None:
    model = str(FORMAL / specification.source)
    code, output = guarded(
        ["typecheck", model], build, f"{specification.main}-typecheck"
    )
    validate_result(code, output, counterexample=False)
    if specification.simulation_mutant_step is not None:
        check_simulation_mutant(
            specification, build, model, specification.simulation_mutant_step
        )
    if not (simulate_only or specification.simulation_only):
        modules = (specification.main,)
        if specification.mutant is not None:
            modules = (*modules, specification.mutant)
        for module in modules:
            code, output = guarded(
                [
                    "verify",
                    model,
                    "--backend=tlc",
                    "--apalache-version=0.62.4",
                    f"--tlc-config={FORMAL / 'tlc.json'}",
                    f"--main={module}",
                    f"--step={specification.verification_step}",
                    "--invariant=Safety",
                    "--verbosity=3",
                ],
                build,
                module,
            )
            validate_result(code, output, counterexample=module != specification.main)
    simulate_model(specification, build, update=update)
    for scenario in specification.scenarios:
        simulate_model(specification, build, update=update, step=scenario)


def simulate_model(
    specification: Model, build: Path, *, update: bool, step: str = "step"
) -> None:
    """Use model actions for both random and deliberately scheduled inputs."""
    model = str(FORMAL / specification.source)
    count = 4 if step == "step" else 1
    prefix = (
        specification.prefix if step == "step" else f"{specification.prefix}_{step}"
    )
    with TemporaryDirectory(dir=build) as temporary:
        directory = Path(temporary)
        code, output = guarded(
            [
                "run",
                model,
                "--backend=typescript",
                f"--main={specification.main}",
                "--invariant=Safety",
                "--seed=1172",
                f"--max-steps={24 if step == 'step' else specification.scenario_steps}",
                f"--max-samples={20 if step == 'step' else 1}",
                f"--n-traces={count}",
                f"--step={step}",
                f"--out-itf={directory}/trace_{{seq}}.itf.json",
                "--verbosity=1",
            ],
            build,
            f"{specification.main}-{step}-simulation",
        )
        validate_result(code, output, counterexample=False)
        expected_paths = [directory / f"trace_{i}.itf.json" for i in range(count)]
        for index, source in enumerate(expected_paths):
            content = canonical_trace(source)
            target = FORMAL / "traces" / f"{prefix}_{index}.itf.json"
            if update:
                target.parent.mkdir(exist_ok=True)
                target.write_text(content, encoding="utf-8")
            elif not target.is_file() or target.read_text(encoding="utf-8") != content:
                msg = (
                    f"Stale Quint oracle: {target}; run tools/verify_quint.py --update"
                )
                raise RuntimeError(msg)


def verify(*, update: bool, simulate_only: bool = False) -> None:
    if not QUINT.is_file():
        msg = (
            "Install the pinned tool first: "
            "npm ci --prefix formal/quint --ignore-scripts"
        )
        raise RuntimeError(msg)
    build = FORMAL / "_build"
    build.mkdir(exist_ok=True)
    for specification in MODELS:
        verify_model(specification, build, update=update, simulate_only=simulate_only)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--update", action="store_true", help="replace committed ITF oracles"
    )
    parser.add_argument(
        "--simulate-only",
        action="store_true",
        help="skip TLC for local oracle development",
    )
    arguments = parser.parse_args()
    verify(update=arguments.update, simulate_only=arguments.simulate_only)


if __name__ == "__main__":
    main()
