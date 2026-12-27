---
type: Decision
title: 資源制限・終了時の後処理・最終出力
description: OS別の資源制限と、プロセス終了・一時ファイル削除・レポート出力の完了条件を整理する。
status: draft
catalog_revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
sources:
- id: environment-pool
  resource: ../../../../crates/hoimin-cli/src/process/environment.rs
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: environment-disposal
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: environment-cleanup
  resource: ../../../../crates/hoimin-cli/src/process/mod.rs
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: environment-admission
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentCleanupAdmission.lean
  revision: 6f723b8a7b4bc4134f16936d79060311c6361859
  working_tree: clean
- id: environment-retry
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetry.lean
  revision: 6f723b8a7b4bc4134f16936d79060311c6361859
  working_tree: clean
- id: environment-bounds
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetryBounds.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: environment-handoff
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentPoolSettlement.lean
  revision: d759320bc1006e94471f5f38a06ec56089fd9b18
  working_tree: clean
- id: environment-session
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentSessionHandoff.lean
  revision: d759320bc1006e94471f5f38a06ec56089fd9b18
  working_tree: clean
- id: managed-inputs
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInputs.lean
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: managed-preflight
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentPreflight.lean
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: managed-selection
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedSelection.lean
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: managed-selection-replay
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedSelectionITF.lean
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: managed-selection-fixture
  resource: ../../../../crates/hoimin-cli/src/fingerprint_inputs/tests/selection.rs
  revision: b4a5cdcd15816271df10df645ef59bad25975f1a
  working_tree: clean
- id: managed-input-fixture
  resource: ../../../../crates/hoimin-cli/src/fingerprint_inputs.rs
  revision: b4a5cdcd15816271df10df645ef59bad25975f1a
  working_tree: clean
- id: managed-selection-simulation
  resource: ../../../../formal/quint/environment_selection.qnt
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: selection-execution
  resource: ../../../../crates/hoimin-cli/src/shell/tests/selection_trace.rs
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: selection-copy
  resource: ../../../../crates/hoimin-cli/src/workspace/copy.rs
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: selection-baseline
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 634ba800bbe61ad99cc5a1ad104189b011a4e31c
  working_tree: clean
- id: managed-completion
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentCompletion.lean
  revision: 044290079e4de967c346517e8628bf95f3f6bc05
  working_tree: clean
- id: managed-completion-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/completion.rs
  revision: 044290079e4de967c346517e8628bf95f3f6bc05
  working_tree: clean
- id: managed-scoring
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentScoring.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-reuse
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentReuse.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-drain
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDrain.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-routing
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRouting.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-dispatch
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDispatch.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-serial
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSerialization.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-binding
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentBinding.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-interruption
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInterruption.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-sticky
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSticky.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-sparse
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparse.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-table
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparseHandoff.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-competing
  resource: ../../../../formal/quint/environment_contention.qnt
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: managed-task-count
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRegistration.lean
  revision: 2488ddbaa745524b1aa5605f6253065c49d7454e
  working_tree: clean
- id: managed-supervisor
  resource: ../../../../crates/hoimin-cli/src/process/blocking.rs
  revision: 2488ddbaa745524b1aa5605f6253065c49d7454e
  working_tree: clean
- id: managed-race-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention.rs
  revision: 2488ddbaa745524b1aa5605f6253065c49d7454e
  working_tree: clean
- id: managed-sparse-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/sparse.rs
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-notification
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphan.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-recovery
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanSettlement.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-walk
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanRegistration.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-convergence
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanLiveness.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-orphan-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan.rs
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-stability
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanStability.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-close
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendClose.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: cleanup-close-model
  resource: ../../../../formal/quint/environment_backend.qnt
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: cleanup-close-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan/backend.rs
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: cleanup-permit
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendPermit.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-database
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentIsolation.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-session
  resource: ../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationSession.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-replay
  resource: ../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationITF.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-notices
  resource: ../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationReport.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-outcomes
  resource: ../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentOutcomes.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-probe
  resource: ../../../../tests/fixtures/database_isolation/replay.py
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: paired-checks
  resource: ../../../../tests/fixtures/database_isolation/test_managed.py
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-notices
  resource: ../../../../formal/quint/managed_environment_test.qnt
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-comparison
  resource: ../../../../formal/quint/database_isolation_test.qnt
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: managed-lease-fixture
  resource: ../../../../crates/hoimin-cli/src/process/environment/tests/disposal/admission.rs
  revision: 044290079e4de967c346517e8628bf95f3f6bc05
  working_tree: clean
- id: managed-simulation
  resource: ../../../../formal/quint/managed_environment.qnt
  revision: 044290079e4de967c346517e8628bf95f3f6bc05
  working_tree: clean
- id: environment-registration
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRegistration.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: environment-liveness
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentLiveness.lean
  revision: b84e11ae2d6eda57e7d2be02d675d8303809326a
  working_tree: clean
- id: environment-reachability
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReachability.lean
  revision: d759320bc1006e94471f5f38a06ec56089fd9b18
  working_tree: clean
- id: environment-report
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReport.lean
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: environment-simulation
  resource: ../../../../formal/quint/environment_disposal.qnt
  revision: d759320bc1006e94471f5f38a06ec56089fd9b18
  working_tree: clean
- id: environment-acknowledgement
  resource: ../../../../crates/hoimin-cli/src/shell/finalization/diagnostics.rs
  revision: d759320bc1006e94471f5f38a06ec56089fd9b18
  working_tree: clean
- id: environment-final-output
  resource: ../../../../crates/hoimin-cli/src/shell/finalization/diagnostics/summary.rs
  revision: 941869a15fefc7470911e18fa0848e4c6b758512
  working_tree: clean
- id: finalization-roots
  resource: ../../../../crates/hoimin-cli/src/shell/finalization/roots.rs
  revision: cd7c747b4aec907ae6d5f2a590c3c82cb610d5ee
  working_tree: clean
- id: environment-replay
  resource: ../../../../tests/fixtures/database_isolation/managed.py
  revision: 750eec4dcf55452369f0067bedadd66d00ab45d6
  working_tree: clean
- id: database-isolation
  resource: ../../work/database-isolation/README.md
  revision: 2488ddbaa745524b1aa5605f6253065c49d7454e
  working_tree: clean
- id: database-guide
  resource: ../../../user/guides/usage.md#tests-that-use-a-database-or-queue
  revision: 6810e352fd19cb1ee68d04b24612f5aa7b936037
  working_tree: clean
- id: reduce-staging-confirmation
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_output.rs
  revision: c238fdeb27ace693f727859d61701325871a0b02
  working_tree: clean
- id: reduce-staging-confirmation-gates
  resource: ../../../../crates/hoimin-cli/src/reduce/runner.rs
  revision: c238fdeb27ace693f727859d61701325871a0b02
  working_tree: clean
- id: reduce-staging-confirmation-model
  resource: ../../../../formal/quint/README.md#staging-confirmation-after-failure
  revision: c238fdeb27ace693f727859d61701325871a0b02
  working_tree: clean
- id: reduce-candidate-preparation-wait
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_trial.rs
  revision: 07de45d218781e0c68120eca1a589121a50f87e3
  working_tree: clean
- id: reduce-candidate-preparation-checkpoints
  resource: ../../../../crates/hoimin-cli/src/reduce/input.rs
  revision: 07de45d218781e0c68120eca1a589121a50f87e3
  working_tree: clean
- id: reduce-candidate-preparation-model
  resource: ../../../../formal/quint/README.md#reduce-candidate-preparation
  revision: 07de45d218781e0c68120eca1a589121a50f87e3
  working_tree: clean
- id: managed-lease
  resource: ../../../../crates/hoimin-cli/src/workspace/owned/lease.rs
  revision: 8f7db5daee0b99dc12ab94b862a063cf564b4e64
  working_tree: clean
- id: managed-lease-model
  resource: ../../../../formal/quint/README.md#managed-root-lease
  revision: de6b85a2bcb485f1ecd6305a96334c0603cd87a4
  working_tree: clean
- id: janitor-removal-lease
  resource: ../../../../crates/hoimin-cli/src/workspace/owned.rs
  revision: 8f7db5daee0b99dc12ab94b862a063cf564b4e64
  working_tree: clean
- id: janitor-removal-lease-replay
  resource: ../../../../crates/hoimin-cli/src/workspace/owned_fault_tests.rs
  revision: 8f7db5daee0b99dc12ab94b862a063cf564b4e64
  working_tree: clean
- id: janitor-removal-lease-model
  resource: ../../../../formal/quint/README.md#startup-janitor-inspection-lease
  revision: de6b85a2bcb485f1ecd6305a96334c0603cd87a4
  working_tree: clean
- id: reduce-trial-preparation-wait
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_trial.rs
  revision: 78e5edd79b9a28361558860ed82a8a3853788f67
  working_tree: clean
- id: reduce-trial-preparation-replay
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_tests.rs
  revision: 78e5edd79b9a28361558860ed82a8a3853788f67
  working_tree: clean
- id: reduce-trial-preparation-model
  resource: ../../../../formal/quint/README.md#reduce-trial-preparation-ownership
  revision: 78e5edd79b9a28361558860ed82a8a3853788f67
  working_tree: clean
- id: reduce-output-directory-admission
  resource: ../../../../crates/hoimin-cli/src/reduce/artifacts.rs
  revision: f42487cc1a26c03ec621e7be4b60fd6522ffc7ee
  working_tree: clean
- id: reduce-output-directory-worker
  resource: ../../../../crates/hoimin-cli/src/reduce/output_directory.rs
  revision: f42487cc1a26c03ec621e7be4b60fd6522ffc7ee
  working_tree: clean
- id: reduce-output-directory-model
  resource: ../../../../formal/quint/README.md#reduce-output-directory-setup
  revision: f42487cc1a26c03ec621e7be4b60fd6522ffc7ee
  working_tree: clean
- id: reduce-final-staging-receipt
  resource: ../../../../crates/hoimin-cli/src/reduce/artifacts.rs
  revision: ca00fdf93d9709eb2555a8352c68ea56864b223e
  working_tree: clean
- id: reduce-final-staging-wait
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_output.rs
  revision: ca00fdf93d9709eb2555a8352c68ea56864b223e
  working_tree: clean
- id: reduce-final-staging-model
  resource: ../../../../formal/quint/README.md#reduce-final-artifact-staging
  revision: ca00fdf93d9709eb2555a8352c68ea56864b223e
  working_tree: clean
- id: reduce-final-read-wait
  resource: ../../../../crates/hoimin-cli/src/reduce/runner.rs
  revision: 23addd09b9821c6bc02dd3f71edf0fc132317ad2
  working_tree: modified
  sha256: b6b1f89f77a54064152c2d490c11fca07eaa6509b0d9c3a44a5948d806b2f17b
- id: reduce-final-read-model
  resource: ../../../../formal/quint/reduce_final_read_wait.qnt
  revision: 23addd09b9821c6bc02dd3f71edf0fc132317ad2
  working_tree: untracked
  sha256: 31493df6ed60c0b8c7edb0cbfb33c0b3cbc6a60034127b91127833a5a41cf578
- id: reduce-final-publication
  resource: ../../../../crates/hoimin-cli/src/reduce/final_publication.rs
  revision: b857af96e4d3ebfa44632941b7e400cbb3fe1347
  working_tree: untracked
  sha256: ae0ad1458b2d556dcab84e0fc80a3f356af767b1ae01db89edef62cf83db648e
- id: reduce-final-publication-model
  resource: ../../../../formal/quint/reduce_final_publication.qnt
  revision: 7c8e89128a5bece78bc8bc340d1242a0c03e3813
  working_tree: modified
  sha256: a7c73c929184539c2d98422d74d3f4e71bca70b282395ec92cc900bfb89510d8
- id: reduce-final-publication-cleanup
  resource: ../../../../crates/hoimin-cli/src/reduce/session.rs
  revision: 7c8e89128a5bece78bc8bc340d1242a0c03e3813
  working_tree: modified
  sha256: f30f4f8605eda52cc85fc25e19c71b5308e64c4f86afe142a0f6d7de65ba8090
- id: reduce-trial-publication
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_trial_publication.rs
  revision: d9ce0ee17a8ab991673d70a050e110851ef4d654
  working_tree: untracked
  sha256: b2b747fca4f64462a0e32f4cb3b141b991261fc664e9b91c890ca55d1be003d1
- id: reduce-trial-publication-admission
  resource: ../../../../crates/hoimin-cli/src/reduce/artifacts.rs
  revision: 7c8e89128a5bece78bc8bc340d1242a0c03e3813
  working_tree: modified
  sha256: c298b23065baca1641921b7b76ea73353ea519cd3520ce60fd2c6e188a6b6bae
- id: reduce-trial-publication-model
  resource: ../../../../formal/quint/reduce_trial_publication.qnt
  revision: 7c8e89128a5bece78bc8bc340d1242a0c03e3813
  working_tree: modified
  sha256: d8466ef8607336e80acc157bce7bd44a718ea78bf037197af9a967c436145e38
- id: reduce-trial-output-scans
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_output.rs
  revision: faf122d3e98d9c16d81380b9ae802ca4088f457e
  working_tree: modified
  sha256: 79f0ffe8f9d236cb44384b364c216fc498d32ab411856f93d11a25bc3ab39b96
- id: reduce-trial-output-models
  resource: ../../../../formal/quint/README.md
  revision: faf122d3e98d9c16d81380b9ae802ca4088f457e
  working_tree: modified
  sha256: 2a4d952867f5425f8a3bc01786264b87247a53582dbb5515df743cb7b9f27ca5
- id: reduce-trial-output-permits
  resource: ../../../../crates/hoimin-cli/src/reduce/runner_output.rs
  revision: be98c277a761c45b8c00fc8c46b22792cdf328b8
  working_tree: clean
- id: reduce-trial-output-permit-model
  resource: ../../../../formal/quint/README.md#reduce-execution-output-publication
  revision: be98c277a761c45b8c00fc8c46b22792cdf328b8
  working_tree: clean
- id: windows-workspace-repair
  resource: ../../work/reports/2026-11-20-windows-workspace-failures.md
  revision: e389cce9beb208c53e832277be4970d0969abc43
  working_tree: clean
  sha256: 34adc8aabbf779237cc8fd79680bf0144b8b8171fd5066c610e047bbc41d2cd2
- id: issue-1082-read
  resource: ../../../../crates/hoimin-cli/src/workspace/root.rs
  revision: 6ad22aaa87c6298f8c84e3a2c00cbd016cf0b7db
  working_tree: modified
  sha256: 1abc6da2fa561f81c26e1a7c36403b4e50a2207db617f63cb217cd3ea32909d7
- id: issue-1082-finite
  resource: ../../../../crates/hoimin-cli/src/finite_file.rs
  revision: 6ad22aaa87c6298f8c84e3a2c00cbd016cf0b7db
  working_tree: modified
  sha256: 7a0b021747f3f1160ccc8a5f06d992cbcb13961fe36cb35e21d157b70b7c20e8
- id: issue-1079-source
  resource: ../../../../crates/hoimin-cli/src/workspace/mutation.rs
  revision: 12b34294ba2f61cd6b26425695b9ff08ed289875
  working_tree: modified
  sha256: 47ba59e5b82f07270917c2f67b750e75b68bacd5554873548589a237e025b9c7
- id: issues-1054-git
  resource: ../../../../crates/hoimin-cli/src/target/git/runner.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: dc8413bb1a987a7b8678a55fae8953f88b9808eb5c2216951c59a9dbf5e9fad2
- id: issues-1054-git-tests
  resource: ../../../../crates/hoimin-cli/tests/changed_git_scope.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: b0413ed62955cfc628cabb816b316e53eac23265de729578a9ee8f0e4349c455
- id: issues-1054-evidence
  resource: ../../work/maintenance/2026-10-21-git-capture-and-streaming-inputs/README.md
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: untracked
  sha256: be5e14dd130bf7616f3847d7837e37cda43cb1464fd50128cbc774e361e233f3
- id: issues-1050-finalization
  resource: ../../../../crates/hoimin-cli/src/shell/finalization.rs
  revision: 5265aa2cc9f36b6b98ded50c6823039d8999b665
  working_tree: untracked
  sha256: 37ad268c0f2b63999caa0223623d60bd3d001ec7bbde6912157eb658e42ba369
- id: issues-1050-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 5265aa2cc9f36b6b98ded50c6823039d8999b665
  working_tree: modified
  sha256: 6bdea41007a4543da57ae78e5e973e68aea2f3e019966cf3e0f69bd6b430f62f
- id: issues-1050-disk
  resource: ../../../../crates/hoimin-core/src/disk.rs
  revision: 5265aa2cc9f36b6b98ded50c6823039d8999b665
  working_tree: modified
  sha256: d4d53195235328516a206f7890e74addb424ae5aaf17d8785ab353ca66986a27
- id: issues-1050-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 5265aa2cc9f36b6b98ded50c6823039d8999b665
  working_tree: modified
  sha256: 993bdb7ea2c5cedbdf931ccdd192940625b8b800a68eee6d318f0b3e70babf54
- id: issues-1050-worker-tests
  resource: ../../../../crates/hoimin-core/tests/worker_candidate_heap.rs
  revision: 5265aa2cc9f36b6b98ded50c6823039d8999b665
  working_tree: untracked
  sha256: 374a31e46c2ee930903c08e659bddea363a1032338582a57b3f48073842e6a22
- id: issue-1012-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: modified
  sha256: dba580bb386e9a027e6affcf7e8007d756a3bf5662fe283f84bf5c56c88d31ec
- id: issue-1012-cli-tests
  resource: ../../../../crates/hoimin-cli/tests/resolved_timeout.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: untracked
  sha256: 3cd512099adcb60d52d55cbf01b645c728bcbcb4b0e6ac53f4ab9def0c142d55
- id: six-perf-record
  resource: ../../work/maintenance/2026-10-21-analysis-and-preview-performance/README.md
  revision: 79f22535197cdc922e12318386102f1806df625e
  working_tree: modified
  sha256: 2361b6b7834e602c1c5a41fed9a31b706cdae9ced91f77ece2a67b83d05a0689
- id: six-perf-worker-depth
  resource: ../../../../crates/hoimin-cli/src/workspace/root.rs
  revision: ab940366085cccfadcfe182bfbf8f447613e25bc
  working_tree: modified
  sha256: 67cf45d6d7b5d689d90bfa95a702ca67da8f482f25f7cfad5b935b4eae195416
- id: six-perf-output
  resource: ../../../../crates/hoimin-cli/src/process/output.rs
  revision: ab940366085cccfadcfe182bfbf8f447613e25bc
  working_tree: modified
  sha256: cab4cc650cb79f9c5decbad9b01286f8cf532923a74a381bb4187f5fb9a3095e
- id: six-perf-output-tests
  resource: ../../../../crates/hoimin-cli/src/process/output_io_tests.rs
  revision: ab940366085cccfadcfe182bfbf8f447613e25bc
  working_tree: modified
  sha256: 3210ae7fc6e4dc5f523e77fe84d45280efcdd6a7baffb72b6e5aa164f674d0d8
- id: issue-1033-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 91b345996357900ee3d7b7f956d80d13c5aacba3
  working_tree: modified
  sha256: 37dad66ee1fc95c3f84e77f9284471717d01d04bf5c15e745d1185b712e2d362
- id: issue-1033-native-tests
  resource: ../../../../crates/hoimin-cli/tests/process_handler.rs
  revision: 91b345996357900ee3d7b7f956d80d13c5aacba3
  working_tree: modified
  sha256: 0df172ff1a4e8cc93447ba8914389d72a192df82de851de08e05a75a05297865
- id: issue-1031-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 3054427a1b1b9a7d2f5cdd1b6ce62053e6c417ac
  working_tree: modified
  sha256: ae1fcd59f16775c4d7306ec5384d6533bddbf9965fd39852a307a72d0cd4184f
- id: issue-1031-store
  resource: ../../../../crates/hoimin-cli/src/analyzer/store.rs
  revision: 3054427a1b1b9a7d2f5cdd1b6ce62053e6c417ac
  working_tree: modified
  sha256: 989870eabbed3c164022ef6f795572a45d9317353917b896402b9e998cbb7dcd
- id: issue-1031-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 3054427a1b1b9a7d2f5cdd1b6ce62053e6c417ac
  working_tree: modified
  sha256: fbab03542f76540a819944f83768705d357f3512b2c126392b33ae0075b975b4
- id: issue-1032-git-runner
  resource: ../../../../crates/hoimin-cli/src/target/git/runner.rs
  working_tree: untracked
  sha256: f27c5ed5246513cd5238457e475bb94bc45a7ef3376e40e0311874d3228b07c5
- id: issue-1034-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 05c909c54a3bdf3485db2c833456fabe83c7dfaf
  working_tree: modified
  sha256: da9a0aa26352ab8b2f5fa2bfd09cc924bfa735c2d4e6b7c5ef32243bfe6cc754
- id: issue-1034-preparation
  resource: ../../../../crates/hoimin-cli/src/shell/preparation.rs
  working_tree: untracked
  sha256: c3dd965cea6e5167b1a22e6c8d9111e514e40b940220b926bca2ea3790f90646
- id: issue-1034-janitor
  resource: ../../../../crates/hoimin-cli/src/workspace/owned.rs
  revision: 05c909c54a3bdf3485db2c833456fabe83c7dfaf
  working_tree: modified
  sha256: e1d464e19679364b74953b66bd64e6337e220651f047a4867d089569d8e0f558
- id: perf-three-manifest
  resource: ../../../../crates/hoimin-cli/src/workspace/manifest.rs
  revision: f72134d76d28d87cd728305ed224f298df41af4a
  working_tree: clean
  sha256: db8d0f3912f72dc6ad945a60a2f559c99faa1726c082d7f5c27188ba9f0ac304
- id: issue-1015-owned
  resource: ../../../../crates/hoimin-cli/src/workspace/owned.rs
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: modified
  sha256: 2ead77fc41dc06d5e545a39d4b57f9b7c80dfcd853d25afa8731e175bf705948
- id: issue-1015-ledger
  resource: ../../../../crates/hoimin-cli/src/workspace/owned/janitor.rs
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: modified
  sha256: 1ff5821eb3fa23182e5c9bc01f3245596d977540e2b356b33616382cbd1efd37
- id: issue-1015-report
  resource: ../../../../crates/hoimin-cli/src/report/mod.rs
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: modified
  sha256: 00f0b00ca22fbbb2a6e7aad7ca1f55ef1aae1571ece85677da1bf8bd9016cf14
- id: issue-994-controlled-metrics
  resource: ../../../../crates/hoimin-cli/tests/metrics_destinations.rs
  revision: 7ea07bbf15c2fd76e126adbf1f0c55320c19fa1b
  working_tree: clean
  sha256: 6b69a54c2db954486edfdfad8d0b731af91b5ccece6dae3c1415db59808ecd38
- id: issue-993-native
  resource: ../../../../crates/hoimin-cli/src/workspace/disk.rs
  revision: 50b9c089ca73aeca2205636a2a9e1823cd244d39
  working_tree: clean
  sha256: ba430a7c74473ce0235dc4f6464a57eab4de8fd1a39f4e9ec03aef15f4102a37
- id: issue-994-admission
  resource: ../../../../crates/hoimin-cli/src/workspace/copy.rs
  revision: 50b9c089ca73aeca2205636a2a9e1823cd244d39
  working_tree: clean
  sha256: 0f8c519144c57122847a66a1becc3cba88c6d6f3f1d94e686ba963854e08cbf0
- id: issue-967-windows
  resource: ../../../../crates/hoimin-cli/src/resource/windows.rs
  revision: 229ce38535142958ab75aa1b0462d8be37dbf77e
  working_tree: modified
  sha256: 55bb71bae538f6df516d024d3f576246c216471314276486abf93da263c853f3
- id: issue-967-notifications
  resource: ../../../../crates/hoimin-cli/src/resource/windows/tests/notification_tests.rs
  working_tree: untracked
  sha256: 3c7eeebfdaa6d8c342d970a1d399cfec444de95191f82e7d92772145eebb2267
- id: issue-967-record
  resource: ../../work/maintenance/2026-10-17-issue-967.md
  working_tree: untracked
  sha256: db2f1e7a498d17a236fa625b4d7d2822625af5407e50738d9b8891127f691c98
- id: issue-963-disk
  resource: ../../../../crates/hoimin-cli/src/workspace/disk.rs
  revision: a72ca276efbb6c98499878f5c1cdeaadd39c23b8
  working_tree: modified
  sha256: bbfc990f0c15213501fb56e45b695b7cfced3148e4b6bb963ccc3abd6970a954
- id: issue-963-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: a72ca276efbb6c98499878f5c1cdeaadd39c23b8
  working_tree: modified
  sha256: 9e2ed121f889b39aa2df1abe7d9237a505e3965e8f84c523ea97d71694a26748
- id: issue-963-record
  resource: ../../work/maintenance/2026-10-17-issue-963.md
  working_tree: untracked
  sha256: 0fe4614d4a7e94a9e735fcd54997f95f35b046d19bf2c413aca6190fc908b200
- id: issue-960-output
  resource: ../../../../crates/hoimin-cli/src/process/output.rs
  revision: 30d158c7ead3252c5c0aa398e8ab1819ffa9d75b
  working_tree: modified
  sha256: 27c0141b77480c1c6172f0020722e0ba549fa7f940805f86f63bf59907821644
- id: issue-960-record
  resource: ../../work/maintenance/2026-10-16-issue-960.md
  working_tree: untracked
  sha256: 6fe4f0f93f4702599f3db2b6ea22b9dc6fe9df7e7440c88077ee0243c132bb62
- id: issue-955-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 578b3657e744c1f6d13b57bcb010bd21bde873c2
  working_tree: modified
  sha256: 509d0eb1f971cb48f2c0cf0f1afbc2db57a69b5065d5b9e614c81d4dd05eaba6
- id: issue-955-record
  resource: ../../work/maintenance/2026-10-16-issue-955.md
  working_tree: untracked
  sha256: ae90f99eb0bd14fa90e1201f0eb151e807f9e0a50526a9ee4c04bb475e0d037d
- id: issue-951-record
  resource: ../../work/maintenance/2026-10-16-issue-951.md
  working_tree: untracked
  sha256: c8172cc46bb7becd150b0f998c3306791c1a615b0e7969a1d6486e1e1f57cfd6
- id: issue-951-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: ddb8ed9504beb04c06bfe11821ebcafffa332714
  working_tree: modified
  sha256: 107d7d1b381395b74eaea54b966219c19dc03223ff22b2e9074aac7f5a17d20a
- id: issue-940-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: b046ca868e98200efbc78742f25134114fca61e26943863557516bf06d0aa096
- id: issue-940-review
  resource: ../../work/maintenance/2026-10-16-issue-940.md
  working_tree: untracked
  sha256: 5757dba4774fa7dd8c558c8490efbde5e24b62cc864078f49168b3141c9d4d96
- id: issue-942-handler
  resource: ../../../../crates/hoimin-cli/src/workspace/mod.rs
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: 8f7149948240914e2fdab37b0083bcf5824cdb13cce45b85f1740c50c080b7ab
- id: issue-942-oracle
  resource: ../../../../crates/hoimin-cli/src/workspace/lean_oracle_tests.rs
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: 05d556049045d6b04d1c2455ab1745d377579315d6f58993d5303d9f4850821c
- id: issue-942-record
  resource: ../../work/maintenance/2026-10-16-issue-942.md
  revision: 190fc4e4a8ca833b2e90234b2a66e12ea60c3b26
  working_tree: modified
  sha256: 17af46bc28c6ef674a0927a1d5077a9fa010cbf5c7dd77b545a4cf47e1f0c8c7
- id: issue-931-handler
  resource: ../../../../crates/hoimin-cli/src/workspace/mod.rs
  revision: 0d3fbc1a1821074d6ba8a2a212116241adc85c4e
  working_tree: modified
  sha256: 236a52a1a1f58b14ae7f5518eeaf80a527491654f44be8ed0663c2ee2631ccd7
- id: issue-941-record
  resource: ../../work/maintenance/2026-10-16-issue-941.md
  revision: 559352dfc0fd0d07600019b9bb2439e0004ade9f
  working_tree: modified
  sha256: bafdc09b906896cc166af07c66bd0466ee6b3f3ff73fd68e4642e49260561c77
- id: issue-941-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 65c842584e36e607e94080fdea669daff70c9e6c
  working_tree: modified
  sha256: d1566b05516dfe1831324a07261b21e7d7ada82e17f6973b73b3c51687dbbe4b
- id: issue-912-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 64ac5038afa1396e7fe237d17dd82641dee25c56
  working_tree: modified
  sha256: 8e5aee879b69eedc3c9477e6374772659f5e2150afd1eb4672b23f96295e7c5f
- id: issue-912-plan
  resource: ../../work/plans/2026-10-15-issue-912.md
  working_tree: untracked
  sha256: b91c0167c0315940d6a71592de308b7b9d4fdd049057f54f51b01b581084355c
- id: issue-943-record
  resource: ../../work/maintenance/2026-10-16-issue-943.md
  revision: ee5f5c653244537aa1bbd02bbb073403146a55ca
  working_tree: modified
  sha256: 7924c54043995f9c8137cd3aeb9b79200c1881df7bf9cf08b1fd39a1c2bc0d6e
- id: issue-943-source
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 65c842584e36e607e94080fdea669daff70c9e6c
  working_tree: modified
  sha256: f518c366fb82193f7062c7c20882fcc69a6b513cfcc796f991d8e49f0ae2161d
- id: issue-897-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 175486b7cb30a665bdf39c1ac7897eb96d9966f7
  working_tree: clean
  sha256: b8d9be1d96cd6a15db19960f607fa4f81d22ce4b4dc9538f1cb0ec1e9d35bd0c
- id: issue-897-design
  resource: ../../work/designs/2026-10-15-issue-897-worker-state-design.md
  revision: 175486b7cb30a665bdf39c1ac7897eb96d9966f7
  working_tree: clean
  sha256: db6d7171357601e158950fa4eeae4dc41fdb79a7411a2e9e5224f9d620997ffb
- id: issue-897-review
  resource: ../../work/reports/2026-10-15-issue-897-review.md
  revision: 0a148fcf5ca511b6ccca489feda2ccbc2429008f
  working_tree: modified
  sha256: c4c11806e1e8b6e9ad722f65c1ce42da8b0277809b4c2b9b039a222058d3bd48
- id: issue-901-core
  resource: ../../../../crates/hoimin-core/src/disk.rs
  revision: 48ae4c0e565656ddf3f0a83dcc8a840bd6b4fec8
  working_tree: clean
- id: issue-901-oracle
  resource: ../../../../crates/hoimin-cli/tests/lean_disk_shutdown_oracle.rs
  revision: 48ae4c0e565656ddf3f0a83dcc8a840bd6b4fec8
  working_tree: clean
- id: issue-900-disk-failure
  resource: disk-failure.md
  working_tree: untracked
  sha256: 30398836956f8fd8687b718ba2c81e835125665d45e0e9ca3a470198b0f1eb60
- id: issue-956-owned
  resource: ../../../../crates/hoimin-cli/src/workspace/owned.rs
  revision: 578b3657e744c1f6d13b57bcb010bd21bde873c2
  working_tree: modified
  sha256: 037cb0b8ed3294240e4d36859c70882674d2f0622c00dcaf8167d22604dbfded
- id: issue-956-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 578b3657e744c1f6d13b57bcb010bd21bde873c2
  working_tree: modified
  sha256: 5fcdd3d6b6704103af83478744e858cebb30bc57c8938cf24d4223ae05c7fe3d
- id: issue-956-record
  resource: ../../work/maintenance/2026-10-16-issue-956.md
  working_tree: untracked
  sha256: a1a9444b446efad468b579ec06a29dad9db05aa1f6c12d52e1babe3621de5b6c
- id: issue-867-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 906ba668de94115ef5ca459af3b5f176d22b1b4e
  working_tree: modified
  sha256: 2713fa8220e276dd5e31e06dffde7828c1a61ecacd45786701adb91aae72a9ad
- id: issue-867-owned
  resource: ../../../../crates/hoimin-cli/src/workspace/owned.rs
  revision: 906ba668de94115ef5ca459af3b5f176d22b1b4e
  working_tree: modified
  sha256: c2fb5ed580bf0ad852fbc43c42504c3cbd9cc418c673c3922b6b88b2c6697e33
- id: issue-858-process
  resource: ../../../../crates/hoimin-cli/src/process/mod.rs
  revision: 6c638da243865273c55886739e9bbf77803f8fcd
  working_tree: modified
  sha256: d0ba6dbcdb372619e61909db4eb3fb08d90acfd6891b842fc23ca940d1a36498
- id: issue-844-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: cd7c747b4aec907ae6d5f2a590c3c82cb610d5ee
  working_tree: clean
- id: readme
  resource: ../../../user/guides/usage.md
  revision: 2831bde6adf75facf0a379b8a915267c278d8511
  working_tree: modified
  sha256: 873ffa0eb321441a2991cd1ea87e1d177c329128f24ad732ab0e81e6ce88a39a
- id: disk
  resource: ../../work/designs/2026-08-27-disk-safe-mutation-execution-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: terminal
  resource: ../../work/designs/2026-07-29-run-finished-terminal-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: delivery
  resource: ../../work/designs/2026-09-08-issue-335-report-shutdown-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: cleanup
  resource: ../../work/reports/2026-09-08-issue-342-resource-audit.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: issue-488
  resource: ../../work/designs/2026-09-11-issue-488-windows-resource-scope-design.md
  working_tree: untracked
  sha256: 9187c4029df0e3f1e0be45f43d11fa4b875201fcbcb7e0a22a4b4c0f31510d4a
- id: issue-487
  resource: ../../work/designs/2026-09-11-issue-487-resource-report-policy-design.md
  working_tree: untracked
  sha256: 81204e5418b7fe3eac61795402199e9427a1b3157f89525d8267cb502d324e80
- id: issue-484
  resource: ../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md
  working_tree: untracked
  sha256: b146daf296d69374ad01ac86d5a5becd30b721b1983d5a54507cd0f1750ef3e7
- id: issue-872-operations
  resource: ../../../../crates/hoimin-cli/src/workspace/operation.rs
  working_tree: untracked
  sha256: b71290b610725a6db3859f1fb47afb8550df81e4c85d138a24469c19810792c5
- id: issue-872-handler
  resource: ../../../../crates/hoimin-cli/src/workspace/mod.rs
  revision: 49a34a63ac4e995bfefb156f85ff3a934b594e6b
  working_tree: modified
  sha256: ab7dd10ba3e60ee0a841115ff81ff36656572587e25dbb3ad19aa7968e91c173
- id: issue-889-lib
  resource: ../../../../crates/hoimin-cli/src/lib.rs
  revision: 18634ef7fb0e5b4cd74ae959e019751af3465ed6
  working_tree: modified
  sha256: 34e86caeada4fd917bd334d151fce0efdadc150d351436a28edba38db7e8bd65
- id: issue-889-shell
  resource: ../../../../crates/hoimin-cli/src/shell.rs
  revision: 18634ef7fb0e5b4cd74ae959e019751af3465ed6
  working_tree: modified
  sha256: 7eda76259a6a9533e0a6656ad7eb60ef2af74e59fc46647d6c9cde3cbc5a8926
- id: issue-889-delivery
  resource: ../../../../crates/hoimin-cli/src/report/delivery.rs
  revision: 18634ef7fb0e5b4cd74ae959e019751af3465ed6
  working_tree: modified
  sha256: f0eb61d7bfd1bae452fe9993d8a058f902fc42c04d68a308dee995f14b52ca5f
- id: issue-913-portable
  resource: ../../../../crates/hoimin-cli/src/resource/portable.rs
  revision: 64ac5038afa1396e7fe237d17dd82641dee25c56
  working_tree: modified
  sha256: ab9cdbedfffa102c302e105a64eb9714ff1d254a4175af8381e64b59e99d2a38
- id: issue-898-design
  resource: ../../work/designs/2026-10-15-issue-898-design.md
  revision: 51c9e26b9d0006cac150b3833cb797a59349bac1
  working_tree: clean
  sha256: 1d6af0050e74da72c5e0fd51f897999a5516350b45ef60a2f4611aaafabdd0c0
- id: issue-898-review
  resource: ../../work/reports/2026-10-15-issue-898-review.md
  revision: 51c9e26b9d0006cac150b3833cb797a59349bac1
  working_tree: modified
  sha256: 66d7bb084d35c74ed50e24d5be9853361853b515ed98a8ca929d23a4e3c91a40
- id: issue-974-boundary
  resource: ../../../../crates/hoimin-cli/src/workspace/root.rs
  revision: 4ebed4457519920e9a28f8f653d8ce96985acdad
  working_tree: clean
  sha256: b784fdfa14c405f37a73c504f5fa26b0455d3eeccc38e12b7c00446db070bbc0
- id: issue-974-evidence
  resource: ../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-1-report.md
  working_tree: untracked
  sha256: 5c44f14a04237b8a8172fbf665e8c868c3cda065ad6257bca504f46f86a214da
- id: issue-972-lifetime
  resource: ../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-7-report.md
  working_tree: untracked
  sha256: 94720f53dfcc7c8db649b2dc5a456e09c2b2f357e6962b300b4d183b3343489b
- id: issue-984-restoration
  resource: ../../work/maintenance/2026-10-19-issue-984-baseline-restoration.md
  revision: d0d2472ed6797fcc07b286af3056e19dccbedc98
  working_tree: clean
  sha256: 7c4907d6190fa9019c36eb65207a3b5685ebc6da4737612022cb9aead5739ee6
- id: issues-1067-windows
  resource: ../../../../crates/hoimin-cli/src/resource/windows.rs
  revision: 8457743c6f1c6a82f89574019d7a251dce309dc8
  working_tree: clean
  sha256: 38f792d82e4f83b1b1fd8f2ece294ca2a7428d8bd959f6fde9a5612d7a209692
---

# Database isolation across test commands

Workspace reset covers a copied, closed database file. For an external
service the project defines the seed, connection routing and cleanup.
The [operating guide](../../../user/guides/usage.md#tests-that-use-a-database-or-queue)
describes the configuration and limits. An ordinary failure inside the
test can still count as a kill.[^database-guide]

Only an explicit environment selection enables hooks. Verification inherits
the selection saved by the plan. A managed worker reserves a fresh handle
before creation. Its reservation selects the command and failure code
together. All three hooks require complete output and exit zero.
Test admission requires a successful create or reset,
including before reuse after timeout.
Preparation failure leaves the handle unavailable. Shutdown seals the
pool before waiting. Only confirmed process and output quiescence permits
destruction. A deferred drain can be observed again. Tracked cleanup work
must settle before backend close. External writers and resources that
outlive a crash require project-side recovery.[^environment-pool]

In the database model, a ready cell has its initial value. A reader
sees its own write across any number of changes to other cells. A
failed preparation closes admission and release waits for all readers.
Lean reconstructs the cells and control state after each step of the
saved Quint schedules.[^database-session][^database-replay]

The managed probe commits at launch, even when the command later times
out. Each launch consumes one writer label and produces one receipt
with the initial value and the value just written. Reset restores the
cell only on success. A stale row after timeout or two names for the
same physical cell can change a passing verdict into a kill.
Cross-checks compare the two models through restoration and release.[^managed-database][^database-comparison]

All reads of a normalized input path must agree. The resolver checks
the parsed project record after processing the exact inputs. Changing
a file back cannot undo an observed conflict. A fixture interleaves
two paths across 64 histories and checks which conflict appears first
or which sorted records remain.[^managed-inputs][^managed-input-fixture]

Hook reload checks the selected project. Preflight then checks the
live inputs and the initial workspace manifest. A dependency excluded
from copying still participates in the live check. Restoring the live
file after capture leaves a stale copy detectable. The 43 fixture
cases exercise these decisions before any child runs.[^managed-preflight][^managed-selection-fixture]

The pending workspace must still match the originals after fingerprint
validation. Once the workers have been created, the scheduler requests
a second comparison before dispatching the baseline. Either check can
reject a plain run. A seed restored between capture and validation can
leave different bytes in the copy, even if no environment was selected.
Both comparisons include directory names, paths, sizes and digests.[^selection-copy][^selection-baseline]

In the single-handle model, shutdown may precede the first reservation.
On closure the number of submissions for disposal equals the number of
reservations, either zero or one. Lean replays each observation in 18
Quint histories. The model copies all three files for every selector
and observes originals through the check before the baseline.
The separate disposal model covers the outcome of a submitted command.[^managed-selection][^managed-selection-simulation][^managed-selection-replay]

The Rust replay uses the same histories at the corresponding observation
points. Conflicting reads use the resolver callback. Other histories
start with plan creation. For executions that reach the run loop the
fixture checks publication, process dispatch and retained leases.
The database and queue cases each observed one ID through create,
reset and destroy.[^selection-execution]

For a managed test receipt, the handler first reads the shared reap
failure flag and then the output failure flag. It checks both readings
together with the completeness of the test output. Another
worker can publish a reap failure after the first read. A subsequent
check can then reject a complete test even if the earlier check passed.
The ordering argument assumes the observed sequence of flag values.
The Rust fixture holds the flags fixed and runs children that exit
zero, exit 75 or receive cancellation after launch.[^managed-completion][^managed-completion-fixture]

A confirmed, non-cancelled result permits one reset on the same handle
while admission remains open. Each reset consumes one such return.
A failed preparation, cancellation or unconfirmed test retires that
handle. Even a retired handle still needs destruction. The replay
uses the original ID from creation to destruction across a baseline
and a later reset request.[^managed-reuse][^managed-lease-fixture]

Only baseline and mutant requests with a configured pool try to reserve
a worker. A plain test can report a worker number without acquiring a
handle. Probes and hooks run directly.[^managed-routing] The shell
registers a request before its first poll. The registry mutex orders claims.
A second request during a reservation is refused even if the first
waiter has left. Once the owner publishes and releases its guard, an
unread result no longer blocks shutdown.[^managed-serial][^managed-competing]

The contention model counts one guard per active request. Cancellation
at the start gate can leave a second guard alive while a blocking thread
destroys the supervisor. The replay holds the request guards at the
publication barrier until that extra guard drops, then checks the exact
count against the trace.[^managed-task-count][^managed-supervisor][^managed-race-fixture]

The first successful claim supplies the handle and saved destroy request.
A reset uses the current run, directory and limits without changing
the saved request. Losing an owned task before its claim leaves the
worker unchanged. Losing it after the claim and before publication can
leave a raw `Reserved` entry with no owner. For reuse and destruction
this has the same effect as retirement.[^managed-binding][^managed-interruption]

After a permanent supervisor failure, at most one prior holder per
worker can still publish a reusable result using an earlier observation.
At most one further claim can succeed per worker. A later drain that sees the
failure cannot authorize a new cleanup batch.[^managed-sticky]

A baseline that exceeds a memory or process limit closes admission.
For an admitted mutant, either limit or a timeout leaves the exact
score unchanged and marks the run incomplete. In the scheduler model
only delivered mutant results before stop contribute to the kill
count. Late results can still release reservations. Closing additional
candidates as unexecuted preserves the kill count and score. Any such
closure makes the report incomplete.[^managed-scoring]

The parallel probe blocks each of two commands until its peer starts.
Both announcements must precede either return. The four possible orders
preserve the summary, even though exchanging the candidate IDs can
invalidate the report. The serial probe has just one order for two
completed candidates.[^database-notices][^managed-outcomes][^managed-notices]
Replay checks the run, candidate, sequence, termination and output
state before comparing the results with the command receipts. A
timeout takes precedence over the exit code a probe recorded before
sleeping.[^database-probe][^environment-replay]

Shutdown assumes that dispatch has stopped with no outstanding right to
insert a registration.[^managed-dispatch] Each live reservation must have
a lifecycle guard. An unpolled request or a supervisor
still being destroyed can keep shutdown waiting even when the worker
pool is idle. Dropping the last registration after the first load
requires a fresh poll. An expired poll can confirm both forms of
quiescence without authorizing a destroy. The first batch requires
those confirmations, remaining time and at least one acquired
handle.[^managed-drain][^managed-lease-fixture]

The first confirmed drain fixes the list of acquired worker IDs.
Later observations keep the same IDs, including those already submitted
for destruction. In the ordinary retry model, settlement means every
configured worker is unused, removed or recorded as a terminal failure.
All acquired handles have confirmed removal exactly when the issue list is empty.
These rules include an empty pool and gaps in worker numbers.
Cleanup preserves the baseline result and the number of kills in every
reachable scheduler history.[^environment-handoff][^environment-session][^managed-simulation]

The registry walks allocated keys in ascending order. A model that scans
a range agrees with that walk exactly when the range covers every worker
that acquired a handle. Counting entries can miss a sparse key. Unique
display names on the issuing requests suffice to identify deferred
workers in every report. A collision can make two different retry
decisions indistinguishable by name.[^managed-sparse][^managed-table]
Six Rust cases exercise keys up to the largest `u32`, reverse the claim
order on that key and check the retained requests and filtered errors.[^managed-sparse-fixture]

The in-memory registry retains failures across shutdown observations.
Dropping a waiter leaves registered tasks running. Only confirmed expiry
before spawn permits another submission. When an observer cannot establish
the outcome, the ID remains visible for recovery. The pool keeps typed
issues until the shell renders them. A timeout preserves termination and
output evidence separately from a missing receipt. The replay checks
child starts and repeated snapshots, including observer cancellation and
a cutoff affecting only one of two workers. Hook execution has its own
context. An output close timeout preserves the known exit for both baseline
and mutant origins.[^environment-disposal]

Each shutdown caller can submit one batch. A new caller must still
confirm reaping and output collection. If either confirmation fails
during cleanup, registered peers can finish but returned commands stay
deferred across later calls. A timeout while waiting for a peer leaves
those confirmations unchanged.[^environment-retry][^environment-simulation]

The [Lean evidence guide](../audits/lean-evidence.md) explains which
environment histories the Rust fixtures can reproduce and how Lean checks
the order of events in each scheduled history.

The registry mutex protects the entire registration walk. An early
child can start during the walk. Publishing its result or reading a
snapshot must wait for the lock. Under this discipline, a completed
walk has the same observable effect as one batch submission. Recheck
this equivalence if a reader can see a partial walk, a publication can
interleave with it or a panic can interrupt it.[^environment-registration]

A task can lose its guard while the caller still holds the registry lock.
The activity count can briefly reach zero before the next registration.
The batch equivalence includes such losses at the end of a complete
walk. A zero sampled partway through cannot certify completion.[^cleanup-walk]

If the task disappears before publishing its result, the registry keeps
an awaiting receipt. That issue reveals neither a live guard nor a
child start. The missing callback cannot return the command for retry.
A deferred peer can still retry if supervisor evidence survives.[^cleanup-notification]
Private Rust tests interrupt a task before launch or after reap and also
submit to a stopped runtime. Loss of output evidence after reap prevents
a further grant for either worker.[^cleanup-orphan-fixture]

Each submission keeps the hook and environment ID, clears the worker's
start gate and supplies a fresh cancellation token and shutdown deadline.
Expiry at entry precedes argument validation. After successful setup a
second clock read can still defer spawn. Invalid arguments consume the
command even though no child starts.[^environment-cleanup][^environment-admission]

In the batch model, a single grant registers every pending ID. For
`n` IDs, at most `C` individual pre-spawn cutoffs and at most `I`
lock, certification and observation steps (including waiter timeouts),
every accepted history reaching `2 * n + 1 + 2 * C + I` commands has
settled. Failures and missing receipts count as settled. Unbounded
polling or expiry can leave work pending indefinitely. Revisit this
bound if a batch can skip a pending ID or another event can return a
command.[^environment-bounds]

For an infinite history, settlement requires and follows from two
conditions together. From each unfinished state some worker must
eventually change its disposal phase, and pre-spawn cutoffs must occur
only finitely often. The model admits endless polling and repeated
expiry as independent ways to prevent settlement. It makes no timing
guarantee for the OS or the hooks.[^environment-liveness]

In the ordinary retry model after the initial drain, settlement is
reachable exactly when both supervisor confirmations remain intact
or no command needs submission.
That path assumes sufficient time and successful execution of the
remaining hooks. Every published failure persists on every path.
A path to an empty issue list also requires that no failure has been
published. Workspace removal still needs its own evidence.[^environment-reachability]

With callback loss, exhausting the work can still leave an awaiting
receipt. Clearing all waiting entries also requires that no callback
has been lost.[^cleanup-recovery] Along an infinite history the ordered
issue list eventually becomes constant exactly when pre-spawn cutoffs
eventually stop. This compares the list at every transition. Repeated
snapshots can miss every cutoff and still look identical.[^cleanup-convergence]

Once dispatch has stopped, reaching backend close at zero activity
with time remaining fixes the issue list and rules out new destroy
launches. This relies on a complete walk when authorized, a shared
deadline and ordered clock reads. A cutoff consumes the remaining
close budget. Permanent loss of supervisor evidence can leave a deferred
entry that can never run.[^cleanup-stability][^cleanup-close] Dropping the shutdown
waiter can release ownership while the blocking job keeps its close
permit. Quint checks a counterexample with separate deadlines. A Rust
fixture holds the job across a second owner's timeout.[^cleanup-close-model][^cleanup-close-fixture]

Cancelling a queued close prevents the call from starting. The queued
closure still holds the permit until the runtime discards it. Any
number of new owners can time out in that interval even if no backend
call has begun.[^cleanup-permit][^cleanup-close-fixture]

The shell lists outstanding causes in worker order. Each handle occurs
at most once if the assigned names are distinct. Until the first write
starts, a new observation replaces the pending message and can clear it.
After dispatch, the message stays fixed until the matching write and
flush acknowledgement. Further observations cannot trigger another
write for that batch.[^environment-report] The paired probe assigns
failure causes by sorted handle name. The baseline receipt identifies
worker zero independently of that order. This lets replay detect a
reversed pair of diagnostics even when both failures have the same
cause.[^environment-replay][^paired-checks]

A workspace receipt permits preparation of an `environment.destroy`
diagnostic. Outer finalization may still dispatch it if no write has
started and time remains. If the waiter is lost, a later flush cannot confirm
the original delivery. Both paths retain unconfirmed IDs in the shell
error and report a shared quiescence failure once in that error.
The library returns those details even when the CLI exits 130. A later
close timeout can still defer cleanup after successful removal of the
delivery root. Refreshing the machine snapshot preserves archive,
disposal and close failures already observed by the shell.[^environment-acknowledgement]

The shell records the machine decision before dispatching the next effects.
After an accepted interrupt during reset, a failure writing the final record,
flushing it or removing the delivery root leaves the CLI status at 130
with either archive choice.[^environment-final-output] A permanently
unavailable writer can keep the CLI from displaying recovery details.[^database-guide]

The shared-state controls reproduced both concurrent overwrite and serial
residue. The models assume distinct resources and equivalent seeds.
Quint samples interleavings. Lean proves local admission, lifetime bounds
and quarantine.[^database-isolation] The managed SQLite replay checks
the calls and verdicts, including Unix cancellation. The optional PostgreSQL
replay covers serial and parallel execution, failed reset and distinct
destroy failures on two workers.[^environment-replay]

[^environment-final-output]: Final record and cleanup fault injection in `crates/hoimin-cli/src/shell/finalization/diagnostics/summary.rs`.
[^environment-acknowledgement]: Generated delivery cases and writer fault injection in `crates/hoimin-cli/src/shell/finalization/diagnostics.rs`.
[^environment-disposal]: [Disposal replay](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs).
[^environment-cleanup]: [Cleanup authorization and submission](../../../../crates/hoimin-cli/src/process/mod.rs).
[^environment-admission]: [Admission checks around setup](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentCleanupAdmission.lean).
[^environment-retry]: [Loss of supervisor evidence across retries](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetry.lean).
[^environment-bounds]: [Settlement under bounded cutoffs and wait steps](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetryBounds.lean).
[^environment-handoff]: [Settlement and clean removal for the original worker table](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentPoolSettlement.lean).
[^environment-session]: [Scheduler results across shutdown](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentSessionHandoff.lean).
[^managed-inputs]: [Path agreement and canonical records](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInputs.lean).
[^managed-preflight]: [Hook reload, snapshot validation and reservation](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentPreflight.lean).
[^managed-selection]: [Reachable reservations and submission counts](../../../../formal/HoiminOracle/HoiminOracle/ManagedSelection.lean).
[^managed-selection-replay]: [Full transition replay and sensitivity controls](../../../../formal/HoiminOracle/HoiminOracle/ManagedSelectionITF.lean).
[^managed-selection-fixture]: [Live and copied files at preflight](../../../../crates/hoimin-cli/src/fingerprint_inputs/tests/selection.rs).
[^managed-input-fixture]: [Resolver and repeated read fixture](../../../../crates/hoimin-cli/src/fingerprint_inputs.rs).
[^managed-selection-simulation]: [Checkpoints before the first reservation](../../../../formal/quint/environment_selection.qnt).
[^selection-execution]: [Shell and registry replay of selection histories](../../../../crates/hoimin-cli/src/shell/tests/selection_trace.rs).
[^selection-copy]: [Snapshot publication and fresh manifest comparisons](../../../../crates/hoimin-cli/src/workspace/copy.rs).
[^selection-baseline]: [Original verification before baseline dispatch](../../../../crates/hoimin-core/src/machine.rs).
[^managed-completion]: [Completion checks and lease eligibility](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentCompletion.lean).
[^managed-completion-fixture]: [Handler evidence and managed child results](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/completion.rs).
[^managed-scoring]: [Resource limits and the summary of delivered results](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentScoring.lean).
[^managed-reuse]: [Per-worker reservation histories](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentReuse.lean).
[^managed-drain]: [Supervisor loads and the first funded disposal batch](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDrain.lean).
[^managed-routing]: [Which registered requests reach a managed slot](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRouting.lean).
[^managed-dispatch]: [Dispatch ownership and ordered registration](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDispatch.lean).
[^managed-serial]: [Sequential histories for competing reservations](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSerialization.lean).
[^managed-binding]: [Retained and refreshed request fields](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentBinding.lean).
[^managed-interruption]: [Loss of an owned lifecycle before publication](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInterruption.lean).
[^managed-sticky]: [Bounds after supervisor failure](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSticky.lean).
[^managed-sparse]: [Worker key order and sufficient bounds](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparse.lean).
[^managed-table]: [From the issuing ticket to the final pool and report](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparseHandoff.lean).
[^managed-competing]: [Competing reservation schedules](../../../../formal/quint/environment_contention.qnt).
[^managed-task-count]: [Projection onto active requests](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRegistration.lean).
[^managed-supervisor]: [Resource ownership through asynchronous destruction](../../../../crates/hoimin-cli/src/process/blocking.rs).
[^managed-race-fixture]: [Replay at hook and test barriers](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention.rs).
[^managed-sparse-fixture]: [Real hook and destroy outcomes on sparse workers](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/sparse.rs).
[^cleanup-notification]: [Retry rights and outstanding receipts](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphan.lean).
[^cleanup-recovery]: [Settlement with lost callbacks](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanSettlement.lean).
[^cleanup-walk]: [Task loss during the registration walk](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanRegistration.lean).
[^cleanup-convergence]: [Stable reports and sparse sampling](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanLiveness.lean).
[^cleanup-orphan-fixture]: [Stopped host and lost publication tests](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan.rs).
[^cleanup-stability]: [Conditions for permanently fixed issues](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanStability.lean).
[^cleanup-close]: [One deadline for cleanup and backend close](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendClose.lean).
[^cleanup-close-model]: [Close permit and shutdown owner interleavings](../../../../formal/quint/environment_backend.qnt).
[^cleanup-close-fixture]: [Close across a shutdown owner handoff](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan/backend.rs).
[^cleanup-permit]: [Lifetime of a queued close permit](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendPermit.lean).
[^managed-database]: [Private writes and launch receipts](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentIsolation.lean).
[^database-session]: [Fresh reads and release across a database session](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationSession.lean).
[^database-replay]: [Reconstruction of database schedules](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationITF.lean).
[^database-notices]: [Serial and overlapping reports for two candidates](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationReport.lean).
[^managed-outcomes]: [From managed worker results to report outcomes](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentOutcomes.lean).
[^database-probe]: [Database command and report checks](../../../../tests/fixtures/database_isolation/replay.py).
[^paired-checks]: [Controls for candidate and worker attribution](../../../../tests/fixtures/database_isolation/test_managed.py).
[^managed-notices]: [Report identity checks during managed execution](../../../../formal/quint/managed_environment_test.qnt).
[^database-comparison]: [Database and worker transition checks](../../../../formal/quint/database_isolation_test.qnt).
[^managed-lease-fixture]: [Admission and shutdown barriers with a real baseline](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/admission.rs).
[^managed-simulation]: [Worker admission, resource limits and disposal](../../../../formal/quint/managed_environment.qnt).
[^environment-registration]: [Registration under the registry mutex](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRegistration.lean).
[^environment-liveness]: [Progress conditions and infinite counterexamples](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentLiveness.lean).
[^environment-reachability]: [Possible continuations and unavoidable failures](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReachability.lean).
[^environment-report]: [Ordered diagnostics and write acknowledgement](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReport.lean).
[^environment-simulation]: [Two-worker disposal simulation](../../../../formal/quint/environment_disposal.qnt).
[^environment-pool]: [Worker environment pool](../../../../crates/hoimin-cli/src/process/environment.rs).
[^environment-replay]: [Managed environment replay](../../../../tests/fixtures/database_isolation/managed.py).
[^database-guide]: [Database and queue operating guide](../../../user/guides/usage.md#tests-that-use-a-database-or-queue).
[^database-isolation]: [Design, observed schedules and model boundaries](../../work/database-isolation/README.md).

# Native names and early copy admission (Issues #993 and #994)

Disk traversal retains native OsStr/UTF-16 names as descriptor-relative I/O
authority and renders separate diagnostic strings. Native-name entries remain
accounted; no-follow, identity, mount and traversal bounds still apply. Linux
invalid-byte fixtures and Windows accepted lone-surrogate fixtures need native
execution. APFS host tests cannot establish Linux name acceptance; the Windows
manual CI step exposes any fixture-admission SKIP in its output.[^issue-993-native]

Preflight inventories unique logical bytes when either immutable copy or owned
limit is configured. Checked multiplication by requested workers rejects known
copy exhaustion before snapshot content writes; the snapshot writer checks the
initial size and each chunk for growth. Copy equality is accepted, while owned
workspace equality keeps its existing rejection. `BudgetLedger` remains the only
mutable reservation authority; the CLI shares core arithmetic and does not grant
a second allowance. Source verification keeps the normal two content passes.
Known budget exhaustion may precede content errors.[^issue-994-admission]

A copy-admission refusal is a modeled run failure: exit 2, no baseline or mutant
work, and an incomplete run summary after cleanup. An authorized metrics sidecar
may record completed target discovery and cleanup while omitting preflight and
execution stages. Destination collision checks still precede admission and
protect selected sources, session databases and ownership locks. Genuine outer
transition errors retain `metrics.incomplete` and withhold the sidecar.[^issue-994-controlled-metrics]

# 制限する資源とディスク監視の範囲

Hoiminは、実行にかかった経過時間（wall-clock時間）、子孫プロセスのメモリ使用量とプロセス数、保持する出力の量、コピーするファイルの量、生成する作業領域の使用量、ファイルシステムの空き容量を別々に扱う。ディスクに関する既定値は次のとおりである。[^readme]

| オプション | 対象 | 既定値 |
| --- | --- | --- |
| `--max-copy-size` | 全ワーカーへコピーするソースファイルの合計量 | 1GiB |
| `--max-workspace-size` | 生成した作業領域とHoiminが所有する出力の使用量 | 8GiB |
| `--min-free-space` | 次の処理を始める前に確保するファイルシステムの空き容量 | 10GiB |

コピー量の上限では、テスト開始後に新しく書き込まれるファイルを制限できない。そのため、ディスク制限の設計では、Hoiminが所有する作業領域の使用量と、その領域を置いたファイルシステムの空き容量をそれぞれ監視する。[^readme][^disk]

この監視は一定間隔で測定する方式であり、全OSで合計使用量の上限を強制する仕組み（portableなhard aggregate quota）ではない。測定の間に子プロセスが空き領域を消費する可能性がある。終了時に作業領域を削除する際も、Hoiminが所有する領域であることと、その領域を使う処理の終了（quiescence）を確認する必要がある。ディスク設計では、プロセスの終了回収、標準出力・標準エラーの読取り完了、監視処理の終了確認を削除の前提としている。[^disk]

# OSごとの制限とプロセス終了の保証

利用方法の公開契約では、OSの機能でメモリとプロセス数の上限を強制する方式（hard enforcement）と、利用できる機能の範囲で制御する方式（best-effort）を区別している。WindowsではJob Object、Linuxでは権限を委譲されたcgroup v2が上限強制の基盤となる。これらを利用できない場合の条件は別に定められており、macOSではメモリ上限を強制しない。[^readme]

WindowsのJob ObjectとLinuxのcgroup v2では、baselineまたはmutantの各rootプロセスと子孫に、それぞれメモリ・プロセス数の上限全量を適用する。Linuxのプロセス数制限はスレッドを含むtask数である。並列度をJとすると合計は各上限のJ倍に近づきうる。Hoiminのrun用の親には合計メモリ・プロセス数の上限を設定せず、ホスト側の祖先の制限は引き続き有効である。resource modeのhardは制限の強制方法を表し、run全体の合計制限を意味しない。[^readme]

Unix向けの共通実装（portable経路）では、Hoiminが直接起動して管理するプロセス（root）が生存中にタイムアウトまたはキャンセルを受けると、そのプロセスグループを終了させ、rootの終了状態を回収する（reap）。rootが自然終了した後に残る子孫プロセスの後処理は保証範囲外である。これは利用方法に記載された契約の要約であり、今回すべてのOSで実測した結果ではない。[^readme]

## Unix portable process-group authority (Issue 913)

The private `ProcessGroup` state stores either no identifier, a signalable PGID,
or a probe-only PGID. Recording root reap removes signal authority immediately.
Reap notification is idempotent; termination and quiescence refresh also disarm
before their fallible existence probe. An error or a present group retains the
probe-only identifier. Only confirmed absence discards it. Drop uses the same
termination path and cannot signal a retained probe-only PGID.[^issue-913-portable]

A missing identifier alone is not absence evidence. `terminated` and
`tree_quiescent` remain independent facts: a successful termination can still
require later quiescence confirmation. This representation adds no cleanup
promise for descendants after root reap, and changes no shared supervisor API,
Windows Job Object, Linux cgroup, CLI, or saved format. The
[verification record](../../work/reports/2026-10-15-issue-913-review.md)
distinguishes fake syscall tests from real OS integration coverage.

[^issue-913-portable]: [Unix portable supervisor state and operations](../../../../crates/hoimin-cli/src/resource/portable.rs).

## Shared explicit-stop routing

Deadline, disk stop and cancellation record their distinct cause, then enter one
private `begin_stop` route. It stops scheduling, captures whether mutation was in
progress, retires pending effects, and selects mutant draining, deferred RunStarted,
finalization or cleanup in that order. Deadline marks incomplete, cancellation marks
interrupted, and disk stop records infrastructure failure/incomplete while retaining
the first disk evidence. The existing terminal, cleanup and session-finish guard runs
before cause recording. EffectFailed retains its separate delivery-failure behavior.
This is an internal extraction without public format changes.[^issue-941-machine]

The [Issue #941 verification record](../../work/maintenance/2026-10-16-issue-941.md)
records cause/phase characterization, generated schedules and sensitivity checks.
Existing formal correspondence is retained; no new theorem is claimed.[^issue-941-record]

[^issue-941-machine]: [Common stop routing](../../../../crates/hoimin-core/src/machine.rs).

[^issue-941-record]: [Issue #941 verification](../../work/maintenance/2026-10-16-issue-941.md).

# 最終結果の確定と出力完了

終了時の設計では、最終レポートとして出力する結果が選択済みになった後は、遅れて届いたキャンセル（cancel）や期限到達（deadline）によって、その結果を変更しない。後処理（cleanup）や最終出力を重ねて開始することもない。[^terminal]

ただし、結果を選択した時点では出力完了は確定していない。状態機械は、対応する出力完了通知（acknowledgement）を受け取って初めて `RunPhase::Finished` へ遷移する。[^terminal]

# レポート書込み中の所有権とディレクトリ削除

ディスク設計では、一時ディレクトリを用途ごとに分ける。実行用のディレクトリ（execution root）には、ソースのコピー、ワーカーの作業領域、プロセス出力、解析用の一時ファイルを置く。レポート出力用のディレクトリ（delivery root）には、最終出力まで保持するJSONレポートの一時データを置く。ここでのrootはディレクトリであり、前述のプロセスのrootとは対象が異なる。[^disk]

CLIとライブラリのrun/verify実行入口は、所有する `Write + Send + 'static` の書込み先（writer）を、完了まで呼出しが戻らない可能性のある処理（blocking操作）へ渡す。書込み完了の通知（acknowledge）は、実際の書込みが成功した後に行う。待機側がタイムアウトしても、blocking操作がwriterとdelivery rootを所有している間は、別の書込みや `flush` を開始せず、そのディレクトリも削除しない。タイムアウトは待機の終了を示すだけで、実行中のI/Oが停止した証拠にはならないためである。[^delivery][^issue-889-delivery]

一方、execution rootの削除可否は、プロセスと作業領域を使う処理が終了したかどうかで判断する。レポート出力が終わっていなくても、独立に安全条件を満たした実行用ディレクトリの後処理は進められる。借用writer向けの実行経路は廃止され、`run_with_writers` と `VerifiedPlan::execute` は所有writerを同じ配送経路へ渡す。短いprogress/review出力は、実行入口が所有するwriterへ同期的に書き込む。[^delivery][^issue-889-lib][^issue-889-shell]

書込み中に停止を観測した場合、停止要求を保持したまま同じ終了期限まで完了を待つ。期限内に完了した書込みの通知を先に受理し、その後で停止要求を適用する。完了通知を捨てると、終了処理が書込み済みの出力を再送する可能性がある。保持中の停止要求は新しい処理の開始を止め、期限後に観測した完了は出力完了として受理しない。[^issue-889-shell]

metricsは元ソースの検証後に書き込まれるため、出力先の衝突検査と最終書込みの許可を結び付ける必要がある。Issue484の設計ではbaseline前の検査結果を最終処理へ渡し、衝突時の書込みを防ぐ。通常のbaseline失敗時のmetricsと、書込み不能時の警告は維持する。[^issue-484]

保存先の同一性を確定できない場合は、実行結果を維持してmetricsの保存を見送り、終了時に `metrics.write` で通知する。未作成の親ディレクトリや対応範囲外の別名もこの扱いとし、既知の衝突をbaseline前に拒否する場合と区別する。[^issue-484]

# 後処理の要求・完了と監査の範囲

後処理を要求しただけでは、ディレクトリの物理削除やプロセスの終了回収（reap）が完了したことにはならない。削除を始める条件と、処理が完了したことを確認する条件を分けて扱う。[^disk][^cleanup]

資源管理の監査では、管理対象の登録情報（registry）を保護するロックと、対象ごとの後処理の所有権を扱っている。ロックを解放してOSの処理を待つ前に、後処理の所有権を確保する設計である。ディレクトリの物理削除と登録情報の更新は別の操作なので、削除済みのカウンターファイルを読み取り対象にしないための管理も必要になる。[^cleanup]

この監査の全ケースは、抽象モデル内だけで確認する `model-only` に分類されている。Rust側のテストは独立した内部テストであり、Leanが生成したテストケース群（corpus）と同じ前提・観測で照合する `strict` な対応検証ではない。このモデルの結果を、OSやRust実装全体の後処理の保証へ広げることはできない。[^cleanup]

# 歴史的設計と再確認する変更

ディスク設計には、当時の `tools/focused_mutation.py` とcargo-mutantsの連携も含まれる。このスクリプトはカタログの対象リビジョンには存在しないため、このカタログでは実行手順として案内しない。同設計の「最大4 jobs」はfocused cargo-mutantsの並列数であり、hoimin CLIの上限としては扱わない。[^disk][^readme]

[境界監査](../audits/boundary-2026-09.md)では、実行方式を表すresource modeの伝播や、Windowsで制限を実行全体（run-wide）へ適用する契約も調査対象になった。OSごとの制限実装（backend）、停止処理、所有権、レポート出力、制限を適用する単位を変更したら、公開説明と各OSで実行確認した範囲を再照合する。

# Windowsの制限単位と実機検証

Issue488では、Windowsのメモリ・プロセス数制限を、baselineまたはmutantのroot processとその子孫から成るtreeごとの上限として公開する。外側のrun用Job Objectは後処理を担い、内側の各Job ObjectがProcessLimitsを強制する。同時実行数を増やすと、合計使用量は設定した1回分の上限を超え得る。新たなrun全体の上限は実装しない。[^issue-488]

メモリはJob Objectが計上するcommit量、プロセス数はroot自身を含む数である。無視されていたconstructor引数を削除し、実際のrequest値とnative APIから読み出した上限を照合する。2つのtreeが同時に動く有限のbarrier試験で制限単位を確認し、違反したtreeへの帰属、正常なsibling、子孫の後処理も検証する。[^issue-488]

Windows Server2025の専用CIジョブでは、native unit25件、handler5件、実際のCLI2件がskipなしで成功した。各treeが96 MiBを同時に保持して合計192 MiBとなり、1回分の上限160 MiBを超えることを確認した。プロセス数も各2、合計4で1回分の上限3を超えた。これは当該fixtureの実測結果であり、すべての環境・実行順序を保証するものではない。macOS上の検査や、抽象モデルだけの性質は、Windowsが設定値を強制した証拠には含めない。[^issue-488]

# 実行方式の情報をレポートへ渡す

Issue487では、選択済みbackendのmodeと安定したmechanism名を、StartRequestedより前に状態機械へ渡す。すべての候補選択経路でこの情報を共有し、runヘッダーや停止時の未実行結果に架空のhard方式を設定しない。資源制限の実装や後処理を変える修正ではない。[^issue-487]

実際のbackend情報を渡したRustの遷移試験と、OSが上限を強制したという実機の証拠は区別する。Windowsの制限単位は独立したIssue488の対象であり、この情報伝播の修正だけでrun全体の上限を保証しない。[^issue-487]

[^readme]: [利用方法](../../../user/guides/usage.md)。
[^disk]: [2026-08-27-disk-safe-mutation-execution-design.md](../../work/designs/2026-08-27-disk-safe-mutation-execution-design.md)。
[^terminal]: [2026-07-29-run-finished-terminal-design.md](../../work/designs/2026-07-29-run-finished-terminal-design.md)。
[^delivery]: [2026-09-08-issue-335-report-shutdown-design.md](../../work/designs/2026-09-08-issue-335-report-shutdown-design.md)。
[^cleanup]: [2026-09-08-issue-342-resource-audit.md](../../work/reports/2026-09-08-issue-342-resource-audit.md)。

[^issue-488]: [2026-09-11-issue-488-windows-resource-scope-design.md](../../work/designs/2026-09-11-issue-488-windows-resource-scope-design.md)。

[^issue-487]: [2026-09-11-issue-487-resource-report-policy-design.md](../../work/designs/2026-09-11-issue-487-resource-report-policy-design.md)。

[^issue-484]: [2026-09-11-issue-484-metrics-destinations-design.md](../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md)。

# Shell coordination entry point (Issue #844)

The [shell module contract](../../../../crates/hoimin-cli/src/shell.rs) maps the
current dispatch, completion-acceptance and finalization boundaries. Consult it
before changing cancellation, deadlines or output failure handling; it points
to the existing guide, native tests and model comparisons. `DiskLifecycle`
controls safety admission. `ExecutionFinalization` records each root request
before removal, so recovery cannot repeat a rejected or outstanding attempt.
It tracks writer release separately from deletion.[^finalization-roots]
Task termination and buffered ownership recovery do not by themselves
acknowledge completion to core.[^issue-844-shell]

The [final output replay](../../work/database-isolation/README.md#final-output-and-cleanup)
checks both observations on the Unix shell. The model assumes reliable
process supervision and does not establish OS cleanup guarantees.[^database-isolation]

[^finalization-roots]: Execution and delivery root ownership in `crates/hoimin-cli/src/shell/finalization/roots.rs`.
[^issue-844-shell]: [Shell coordination contract](../../../../crates/hoimin-cli/src/shell.rs).

# Process lifecycle API (Issue #858)

The [process module contract](../../../../crates/hoimin-cli/src/process/mod.rs)
separates owned lifecycle tasks, cancellation requests, drain evidence and
backend release. Dropping the caller's waiting future detaches the owned task;
the runtime must remain alive for it to progress. Cancellation requests do not
acknowledge termination, reap or output collection.[^issue-858-process]

`drain_for_shutdown` observes tracked activity and then attempts backend close
within the remaining shutdown budget. Callers coordinate dispatch, in-flight
setup and cancellation. Unmanaged requests remain reusable. The managed
worker pool closes permanently across handler clones.[^environment-pool] Reap and
output-quiescence evidence remain distinct from output validity and secondary
close errors. A close timeout does not erase already-observed drain evidence
and does not preempt blocking cleanup.[^issue-858-process]

This documents the existing implementation and backend limits. It adds no
shutdown guarantee, OS coverage or formal proof; the shell contract above and
[deadline invariants](../../guides/contributing.md#shutdown-deadline-invariants) retain
their coordination role.

[^issue-858-process]: [Process lifecycle contract](../../../../crates/hoimin-cli/src/process/mod.rs).

# Cleanup classification and retry evidence (Issue #867)

The shell preserves Failed and Deferred cleanup classifications through ordinary
execution, delivery and outer finalization. Recordless thread failures carry their typed
kind; an unverified remaining root still forces deferral. Marker work cannot
rename the root, so its failure may retain the known active path. Production
diagnostic codes and text, bounded details and primary/secondary errors retain
their existing meaning.[^issue-867-shell]

Workspace cleanup attaches internal coordinator-contention evidence for busy
process and file locks. The shell retries that evidence within the original
absolute deadline; diagnostic wording and detail truncation do not decide retry
eligibility. Live-child, deadline and integrity deferrals carry no contention
reason. This metadata adds no report field or state-machine transition, and the
janitor and output acknowledgement conditions remain unchanged.[^issue-867-owned][^issue-867-shell]

The [implementation and verification record](../../work/plans/2026-10-14-issue-867.md)
separates behavioral regression failures, executed Windows checks and static
review. The existing Lean-model adapters do not prove every Rust/OS execution;
the Unix shutdown correspondence case is outside this Windows run.

## Single internal cleanup result (Issue #956)

`CleanupRecord` owns one `CleanupDisposition`: Clean, Failed, or Deferred with
optional coordinator-contention evidence. Only Deferred can carry retry evidence.
The shell outcome pairs this record with presentation text; it derives disk
classification from the record in normal and outer execution/delivery cleanup.
There is no second status to synchronize.[^issue-956-owned][^issue-956-shell]

`CleanupEvidence` keeps counts, bounded diagnostics and remaining-root evidence
independent from the disposition. A timeout or interrupted wait cannot certify a
renamed root. Marker errors retain the original disposition and remain secondary
for otherwise clean delivery. Retained and CleanupAfterDelivery belong only to
public reports; when no execution record exists, report enrichment reconstructs
evidence without constructing an internal cleanup result.[^issue-956-shell]

The [maintenance record](../../work/maintenance/2026-10-16-issue-956.md) distinguishes
compile-red for the internal API from preserved-behavior tests. Retry deadlines,
the 10 ms contention interval, janitor policy and Lean transitions are unchanged.
Recheck these boundaries when adding outcomes, retry reasons or report-only
statuses. Native validation is macOS-only; platform-specific source review is
not Windows/Linux execution evidence.[^issue-956-record]

[^issue-956-owned]: [Internal cleanup disposition and evidence](../../../../crates/hoimin-cli/src/workspace/owned.rs).
[^issue-956-shell]: [Cleanup classification consumers and report projection](../../../../crates/hoimin-cli/src/shell.rs).
[^issue-956-record]: [Issue 956 implementation and verification](../../work/maintenance/2026-10-16-issue-956.md).

[^issue-867-shell]: [Typed shell cleanup boundaries](../../../../crates/hoimin-cli/src/shell.rs).
[^issue-867-owned]: [Owned workspace cleanup evidence](../../../../crates/hoimin-cli/src/workspace/owned.rs).


## Exclusive worker workspace ownership (Issue #942)

The handler has one worker-ID registry. Each `WorkerSlot` owns an Active workspace
or a workspace awaiting cleanup. Task completions carry one Active workspace,
one PendingCleanup workspace, or no workspace. Failed Apply still returns
Active ownership; Verify returns none. Acceptance rejects an already-registered
ID across both classifications and preserves the first owner. These private
states replace independent maps and completion options; they do not extend
scheduler in-flight or managed-root lifecycle state.[^issue-942-handler]

Active-only lookup, command environment construction, Apply and Reset leave
pending ownership untouched. Create validates its grant before cleaning pending
state and drops cleaned ownership before replacement. Cleanup and close attempt
both classes, retain slots on failure, and report the first active-worker error
before pending-worker errors, with worker-ID order within each class. Janitor
transfer retains both classes. Copy allowance and reset/discard error policy
remain in the existing operation implementation.[^issue-942-handler]

The implementation record separates actual cross-state rejection RED/GREEN
regressions from preserved-behavior characterizations. New filesystem tables
cover duplicate acceptance, Verify, reset discard success, cleanup failure and
janitor transfer; a generated operation-sequence property checks pending
admission. Existing Lean adapters project the enum back to their original
active/pending/task-owned observations. The existing corpus and model are
unchanged, with no new proof claim. No public interface, CLI or saved-format
migration is required.[^issue-942-record][^issue-942-oracle]

Recheck these contracts when changing completion acceptance, active-only
admission, cleanup traversal or ownership accounting.

[^issue-942-handler]: [Worker registry and completion ownership](../../../../crates/hoimin-cli/src/workspace/mod.rs).
[^issue-942-oracle]: [Existing workspace lifecycle oracle adapter](../../../../crates/hoimin-cli/src/workspace/lean_oracle_tests.rs).
[^issue-942-record]: [Issue 942 implementation and verification](../../work/maintenance/2026-10-16-issue-942.md).

# Shared workspace operation policy (Issue #872)

Synchronous handlers and owned tasks use one private create/reset policy.
Creation validates a grant before touching pending cleanup, drops cleaned
ownership before replacement, and retains copied-import-root rejection as
pending cleanup. Reset discards a failed worker and retains pending ownership
if discard also fails. Depth errors remain primary; other reset failures retain
the original error followed by the discard diagnostic.[^issue-872-operations]

The operation outcome carries either one active workspace or an error with
optional pending ownership. Prepare transfers ownership to an owned task;
execute returns surviving ownership in its completion; acceptance restores the
handler registries. These boundaries preserve parallel execution and the
existing duplicate-completion checks. At the Issue #872 revision, synchronous
apply retained its explicit candidate argument while owned apply used the request
candidate.[^issue-872-handler] The current single-candidate API is described
[below](#apply-requests-have-one-candidate).

The [implementation and verification record](../../work/plans/2026-10-14-issue-872.md)
records characterization-first tests and the Windows validation scope. This
extraction changes no retry condition, reservation contract, state transition,
public signature, report or saved format. The existing Lean workspace adapters
remain comparison evidence; this work adds no Lean model or proof.

[^issue-872-operations]: [Shared create and reset policy](../../../../crates/hoimin-cli/src/workspace/operation.rs).
[^issue-872-handler]: [Workspace ownership entry points](../../../../crates/hoimin-cli/src/workspace/mod.rs).

[^issue-889-lib]: [Owned writer implementation](../../../../crates/hoimin-cli/src/lib.rs).

[^issue-889-shell]: [Owned writer implementation](../../../../crates/hoimin-cli/src/shell.rs).

[^issue-889-delivery]: [Owned writer implementation](../../../../crates/hoimin-cli/src/report/delivery.rs).

## Issue 898: プロセス要求の必須メタデータ

`RunProcess<C>` の `context` が用途別の必須情報を持つ。
Baseline の effect は worker と run ID を持つ `BaselineContext`、
Mutant の effect はさらに mutant ID を持つ `MutantContext` のみを受け取る。
単独の probe は workspace 情報を持たない `ProbeContext` を使う。
旧形式の独立した Option フィールドと、不足した context は読み込まない。
public report の形式・バージョンは変わらない。[^issue-898-design]

shell は baseline/mutant の context から環境を作り、継承された HOIMIN の
worker/run/mutant 変数を大文字小文字を区別せず削除する。
worker root と run ID は必須値を設定し、mutant ID は mutant の場合だけ設定する。
runner は型付き要求を消費した後に一つの private enum にまとめる。
ログと completion の Option は probe/baseline の正当な欠如を表す投影であり、
workspace 要求の不足を補うためには使わない。
終了時の cancellation、output drain、metrics の順序は維持する。
Windows での検証では、最初の全体実行で mypy の1件が `not_run` となった。
原因は未確定である。単独再実行と contracts を有効にした end-to-end 全体は通過した。
実行した範囲と未確認事項はレビュー記録を参照する。[^issue-898-review]

[^issue-898-design]: [Issue 898 typed process requests](../../work/designs/2026-10-15-issue-898-design.md)。用途ごとの必須値と共有 runner の責務。

[^issue-898-review]: [Issue 898 review and verification](../../work/reports/2026-10-15-issue-898-review.md)。実行結果、5回の検証レビュー、未確定の mypy 失敗。

## Worker membership and scheduling state

The worker map owns worker membership. Creation advances to materialization
verification only after its length reaches jobs; effect identity and worker bounds
remain independently checked. There is no parallel created-worker set. Mutant
limits continue to use scheduled_mutants and incomplete outcomes; a write-only
limit-reached flag is unnecessary. No public contract changes.[^issue-943-source]

See the [Issue #943 implementation record](../../work/maintenance/2026-10-16-issue-943.md)
for current verification and review evidence.[^issue-943-record]

[^issue-943-source]: [Single-owner state](../../../../crates/hoimin-core/src/machine.rs).

[^issue-943-record]: [Issue #943 verification](../../work/maintenance/2026-10-16-issue-943.md).

## Worker execution ownership

The private WorkerState enum owns each phase's required data. Ready represents a loaded candidate before dispatch. Persisting and Finishing own the complete result, including its candidate; Idle, Reading and Resetting own neither. An acknowledged finished output releases result data before workspace reset.[^issue-897-machine][^issue-897-design]

Stop recovery consumes worker states. Persisting records the classified result once, while Finishing replays the result without recounting it. Synthetic states preserve output start/finish balancing. Pending-effect identity validation, worker bounds and retirement checks remain separate responsibilities. Existing generated adversarial schedules characterize this behavior; the review distinguishes the original full-run fixture failures from the final contracts and affected-suite checks on the typed-outcome dependency.[^issue-897-machine][^issue-897-review]

[^issue-897-machine]: [Worker state and transitions](../../../../crates/hoimin-core/src/machine.rs).
[^issue-897-design]: [Worker-owned execution state](../../work/designs/2026-10-15-issue-897-worker-state-design.md).
[^issue-897-review]: [Review and verification record](../../work/reports/2026-10-15-issue-897-review.md).

## Typed disk stop evidence

The [disk failure contract](disk-failure.md) describes required reason payloads,
first-stop retention, complete secondary evidence equality, and the intentional
saved failure format change. Report projection keeps its existing byte-count and
message fields. This representation change does not add an OS cleanup guarantee.[^issue-900-disk-failure]

[^issue-900-disk-failure]: [Typed disk failure contract](disk-failure.md).

# Root cleanup state

For maintainers changing core cleanup transitions, `DiskLifecycle` owns one
registration-ordered `Vec<DiskRootEntry>`. Each entry contains a root ID and one
`DiskCleanupState`: `NotRequested`, `Requested`, or
`Completed(DiskCleanupOutcome)`. Snapshots clone these entries in registration
order, independently of cleanup request/completion order. Failed and Deferred
outcomes retain their complete messages.[^issue-901-core] Secondary diagnostics retain their
existing observation order and exact-evidence deduplication.

Requests require an owned, unrequested root, no active work, and settled process,
output and monitor components. Delivery requests also wait for the report to
settle. Clean and Failed completions require all safety components to succeed;
Retained and Deferred preserve their separate meaning. A
`Completed(Deferred(...))` entry records the observed attempt and keeps finish
blocked. Execution may finish with Clean, Failed or Retained after other finish
conditions settle; Delivery must be Clean. Finish always requires report success.

The typed root collection replaces the earlier membership-list snapshot API.
Delivery identity derives from `DiskRootId`; there is one state to replace for
each request/completion. CLI arguments and disk report serialization stay the
same. The Lean oracle keeps its abstract membership representation; the runtime
adapter validates those memberships and constructs typed expected entries in
registration order. It compares stop, secondary stop labels, components,
acceptance and rejection points separately. See the
[Issue 901 implementation record](../../work/plans/2026-10-15-issue-901.md)
for review findings, tests and the boundary of that correspondence.[^issue-901-oracle]

[^issue-901-core]: [Typed root cleanup lifecycle](../../../../crates/hoimin-core/src/disk.rs).
[^issue-901-oracle]: [Validated formal-to-typed root observation adapter](../../../../crates/hoimin-cli/tests/lean_disk_shutdown_oracle.rs).

## Ordered candidate discovery and stop ownership

Ordered selection retains its stable, deduplicated requested IDs across two
private phases. `Collecting` owns a set of accepted selected IDs; `Ready` owns
the remaining IDs in request order. Neither phase owns candidate bodies.
End-of-spool validation rejects the first missing requested ID before dispatch,
even when all requested IDs were found before the final record. This supersedes
the body-owning phases introduced by Issue #912.[^issue-1031-machine]

The I/O replay owner holds the sequential cursor and positions for selected IDs
only. A successful sequential read replaces that ID's position, so the last
duplicate body wins. `CandidateReadTarget::Id` reads directly from the indexed
position and validates identity without advancing discovery. Core requests at
most one read at a time and only for an available worker; returned effects and
worker states may own body copies, bounded by jobs.[^issue-1031-store]

A stop consumes the current phase and leaves an empty Ready state. During
discovery, only IDs accepted by core become NotRun; undiscovered IDs produce
neither results nor missing-ID errors. A pending indexed read keeps its ID in
the worker, so retiring or repeating a stop cannot lose it. Worker-owned bodies
and unloaded IDs join the drain in request order. A failed indexed read is
consumed once, records an infrastructure failure, and permits the remaining IDs
to drain; an unavailable body cannot produce a candidate result.
[^issue-1031-machine]

Shell transfers the replay owner into each blocking read and restores it on
completion, including read errors and retired completions during shutdown.
Shutdown drains those tasks before issuing replacement reads. A retired discovery
completion may update the physical index but cannot add an ID to core's accepted
membership. Discarding a successful sequential completion rewinds its one-record
position checkpoint. This lets stopped All/Explicit runs reread the unaccepted
candidate instead of omitting its NotRun result. Indexed reads, errors and EOF
clear that checkpoint; they cannot rewind an earlier accepted record.
`max_mutants`, budget observation and report acknowledgements retain their
existing responsibilities.[^issue-1031-shell]

The [Issue #912 review record](../../work/plans/2026-10-15-issue-912-review.md)
records characterization, manual sensitivity checks and executed verification.
The design reuses the existing machine scheduling oracle; it does not add or
claim a new Lean proof.[^issue-912-plan]

[^issue-912-machine]: [Core run machine](../../../../crates/hoimin-core/src/machine.rs), Issue #912 private ordered collection phase.
[^issue-912-plan]: [Issue #912 design and implementation plan](../../work/plans/2026-10-15-issue-912.md).
[^issue-1031-machine]: [Logical candidate requests and stopped draining](../../../../crates/hoimin-core/src/machine.rs).
[^issue-1031-store]: [I/O-owned candidate replay](../../../../crates/hoimin-cli/src/analyzer/store.rs).
[^issue-1031-shell]: [Blocking read ownership](../../../../crates/hoimin-cli/src/shell.rs).

## Apply requests have one candidate

`WorkspaceHandler::handle_apply_mutation(request)` and owned apply tasks use
`ApplyMutation.candidate` as their only candidate input. Synchronous callers
remove the separate candidate argument and its redundant clone. Successful
application mutates the worker copy; invalid candidates leave its bytes intact.
Both outcomes retain the worker. The owned path still transfers ownership through
prepare, execute and accept; cleanup and recovery policy are unchanged. This
supersedes the synchronous candidate precedence retained by Issue #872, without
changing CLI, report or saved formats.[^issue-931-handler]

The [Issue #931 implementation record](../../work/plans/2026-10-16-issue-931.md)
separates new two-path filesystem tests from existing Lean-derived lifecycle
comparisons. This change adds no formal model or proof.

[^issue-931-handler]: [Single-candidate workspace apply entry point](../../../../crates/hoimin-cli/src/workspace/mod.rs).

## Synthetic outcome ownership (Issue 940)

The machine retains a private `SyntheticOutcome::Reused(ReusedMutationStatus) |
NotRun` in the worker state until finished-output acknowledgement. Stop recovery
moves that value through the stopped-candidate queue. Output actions contain only
the worker ID, so normal ACK and drain read the same outcome. The machine records
its status after the finished ACK and rejects retired or duplicate effect IDs
before dispatch. It projects the outcome into the existing public report type.
[^issue-940-machine]

The characterization tables cover both reusable statuses, NotRun, stopped start
and finish outputs, retry and late/duplicate ACKs. Existing adversarial schedules
and Lean oracle correspondence retain their recorded scope. Recheck these paths
when changing output ownership, retirement or summary timing.
[^issue-940-review]

[^issue-940-machine]: [Synthetic state and ACK transitions](../../../../crates/hoimin-core/src/machine.rs).
[^issue-940-review]: [Issue 940 review and verification](../../work/maintenance/2026-10-16-issue-940.md).

## Request-derived worker dispatch (Issue #951)

Shell worker preparation keeps the runner request together with a private
Baseline/Mutant context derived from its typed request. `spawn_process` accepts
this prepared request without separate worker or purpose arguments. Probe has
no workspace-context implementation and cannot enter this preparation boundary.
The shared process runner keeps its existing representation.[^issue-951-shell]

Completions retain their worker context after the runner consumes the request.
`EffectFailed` and retired events do not supply enough payload information to
recover it. Successful event selection, ordinary completion metrics and shutdown
drain use the retained context. Baseline consumes a completion but contributes
no executed-mutant count; discarded mutant completions close running metrics
without increasing that count. The pre-existing post-drain disk-stop path still
closes the observed worker metric for either role. Admission, cancellation,
JoinSet/in-flight accounting and independent process/output-drain evidence keep
their existing ordering.[^issue-951-shell]

The [implementation and verification record](../../work/maintenance/2026-10-16-issue-951.md)
records the API compile check, parameterized role cases, generated drain sequences
and actual validation scope.[^issue-951-record] This internal type refactor introduces no public
format or state-transition change and no new Lean model or proof. Recheck this
boundary when adding a worker process role or changing completion acceptance.

[^issue-951-shell]: [Prepared worker requests and retained completion identity](../../../../crates/hoimin-cli/src/shell.rs).

[^issue-951-record]: [Issue 951 design, implementation and verification reviews](../../work/maintenance/2026-10-16-issue-951.md).

## Pending-owned output continuations (Issue #955)

Each pending output owns one private `OutputContinuation`: baseline with no
continuation, run start/end, diagnostic, analysis diagnostic, budget warning, or
normal/synthetic worker start/end. The registration boundary accepts output and
continuation together; ordinary effect registration checks that returned outputs
already have this record. No separate action map or singleton output ID remains.
Accepted ACK and failure consume the same pending record, while retirement drops
it together with the effect. Wrong-kind, unknown, duplicate and retired completion
checks retain their precedence.[^issue-955-machine]

The run-finished stop guard derives its condition from pending output ownership.
Failure handling captures that condition before completion acceptance, preserving
terminal handling when another outstanding effect fails. Report-started history
and stop-after-start control remain separate flags. Baseline output ACK produces
no new work. Since Issue #984, successful baseline output is requested alongside
worker restoration; only the restoration ACK permits the next execution phase.
Baseline failure retains finalization. Worker output continuations retain only
worker identity; synthetic outcomes remain owned by the worker until
finished-output ACK.[^issue-955-machine][^issue-984-restoration]

The [implementation record](../../work/maintenance/2026-10-16-issue-955.md) distinguishes
new-API compile-red from preserved-behavior tests and records the validation
scope. Existing Lean corpus comparisons exercise the same transition rules; this
ownership change introduces no model or new proof. Recheck registration timing,
stop guards and failure routing when adding an output continuation.
[^issue-955-record]

[^issue-955-machine]: [Pending completion ownership](../../../../crates/hoimin-core/src/machine.rs).
[^issue-955-record]: [Issue 955 implementation and verification](../../work/maintenance/2026-10-16-issue-955.md).

## Output collector sink ownership (Issue #960)

During reception, the collector owns one `io::Result<S>`: a usable sink or the
first creation/write error. Only `Ok` permits a ring write. A failed write
replaces that result with `Err`, dropping the sink before the next receive and
preventing subsequent writes or finalization. The collector still counts each
chunk with saturating arithmetic and drains until channel EOF. It propagates a
saved error only after EOF; otherwise it extracts the sink and finalizes once,
returning any finalize error.[^issue-960-output]

This changes the private representation of existing behavior. Ring retention,
marker thresholds and zero-capacity handling use the same implementation.
The [implementation record](../../work/maintenance/2026-10-16-issue-960.md) separates
baseline characterization, deliberate test-sensitivity faults and current checks.
Its lifetime test observes destruction before sender closure and call counts;
its finalize test checks error propagation after successful writes. Existing
ordered-stream corpus comparisons retain their original scope, with no new
Lean model or proof. Recheck ownership and EOF completion when changing sink
failure handling.[^issue-960-record]

[^issue-960-output]: [Output collection and fault tests](../../../../crates/hoimin-cli/src/process/output.rs).
[^issue-960-record]: [Issue 960 implementation and verification](../../work/maintenance/2026-10-16-issue-960.md).


## Disk statistics from retained history (Issue #963)

Monitor statistics retain each successfully sampled filesystem's first capacity
and minimum capacity. The global minimum derives from those retained minima on
the same snapshot. No accepted samples yield `None`; a measured zero yields
`Some(0)`. Missing filesystems keep their history, including when they later
reappear. The monitor no longer stores unused latest values or an independently
updated global minimum.[^issue-963-disk]

Heartbeat errors, measurement errors and empty capacity maps leave successful
statistics unchanged. Valid nonempty readings contribute before stop evaluation,
including readings that trigger a stop and readings after a sticky stop. Policy
still uses the current reading. End-of-run capacity remains a separate filesystem
query; it is not the last periodic sample or the historical minimum.
[^issue-963-disk][^issue-963-shell]

The [implementation record](../../work/maintenance/2026-10-17-issue-963.md) separates
baseline characterization, deliberate mutation sensitivity and current checks.
A bounded property test compares historical minima with independently flattened
raw inputs. Existing disk shutdown corpus checks retain their lifecycle scope;
this change adds no Lean model or proof. Recheck the equivalence if history is
pruned, acceptance rules change or aggregation moves across snapshot boundaries.
[^issue-963-record]

[^issue-963-disk]: [Disk measurement acceptance and retained statistics](../../../../crates/hoimin-cli/src/workspace/disk.rs).
[^issue-963-shell]: [Final disk report and independent end-capacity query](../../../../crates/hoimin-cli/src/shell.rs).
[^issue-963-record]: [Issue 963 design, implementation and verification reviews](../../work/maintenance/2026-10-17-issue-963.md).

## Windows root notification interest (Issue #967)

An active root's `record_exit` flag says whether a supervisor still needs its
exit evidence. Successful attachment sets it; assigned roots whose attachment
fails and detached roots clear it. Clearing interest retains the root ID, PID
and owned process handle until a corresponding exit packet or a confirmed empty
run job releases that generation. Only interested roots enter `exited_roots`.
Run-wide memory/process-limit packets are ignored because they cannot identify
the offending tree. Each nested job's completion port classifies its own limits,
with memory taking precedence when both limit packets are observed.
[^issue-967-windows]

Exit waiting owns a cloned process handle outside the registry mutex and drains
notifications again after waiting. Queued exit evidence takes precedence over
the signaled-handle fallback. The fallback clears interest while retaining the
generation; wait errors and timeouts retain the registration for retry. The
[implementation record](../../work/maintenance/2026-10-17-issue-967.md) separates native
Windows checks, bounded event-sequence tests and existing Lean oracle scope.
Those models do not establish Win32 notification delivery or PID-generation
correctness. Recheck these invariants when changing attachment, detachment or
completion-port handling.[^issue-967-windows][^issue-967-record]

Finite notification cases and a bounded event-sequence property test check
interest and PID-generation order against independent expectations. The
Windows regression procedure runs these alongside the native lifecycle
fixtures.[^issue-967-notifications]

[^issue-967-windows]: [Windows job ownership, exit waiting and notification handling](../../../../crates/hoimin-cli/src/resource/windows.rs).
[^issue-967-record]: [Issue 967 design, review and verification](../../work/maintenance/2026-10-17-issue-967.md).
[^issue-967-notifications]: [Finite notification cases and bounded generation-order test](../../../../crates/hoimin-cli/src/resource/windows/tests/notification_tests.rs).

# Shared-inode mutation protection (Issue #974)

`MutationFile::into_writable` checks descriptor link count before chmod and again
before returning a writable handle. More than one link fails with
`workspace.mutation.shared`; matching contents and permissions do not authorize
a write. The boundary covers first mutation after baseline and mutation after
reset. It retains parent/handle identity checks and symlink/reparse rejection.
Cleanup avoids changing external shared-file permissions, accepting an existing
cleanup error when safe readonly unlink is unsupported.[^issue-974-boundary][^issue-974-evidence]

Native macOS regressions cover original and external sentinel contents and
permissions, readonly cleanup, independent writes and mismatches. Unix and
Windows implementations and native regression cases exist; local Windows/Linux
execution is not claimed. Hoimin's protection of its own writes is not a sandbox
for the test command.[^issue-974-evidence]

The shell constructs the analyzer with immutable session settings and retains
managed spool ownership through detached work. Cancellation or return from a
waiting future does not establish worker exit or permit recursive cleanup.
Payload leases also survive until worker-held data drops; the
[analyzer contract](analyzer.md#retained-candidate-payload-issue-978) defines that
separate accounting lifetime.[^issue-972-lifetime]

[^issue-974-boundary]: [Descriptor mutation and cleanup checks](../../../../crates/hoimin-cli/src/workspace/root.rs).
[^issue-974-evidence]: [Shared-inode protection and native limitations](../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-1-report.md).
[^issue-972-lifetime]: [Fixed settings, interruption and managed-owner verification](../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-7-report.md).


# Baseline restoration gates dispatch (Issue #984)

A successful baseline enters `RunPhase::BaselineRestoration` with worker 0 in
`Resetting`. The existing owned reset operation restores the preflight snapshot,
including files created or changed by the baseline. The matching `WorkerReset`
completion alone permits the normal analysis or ordered-candidate budget check.
Baseline output acknowledgement remains independent, so neither its arrival order
nor a second clean flag determines whether mutation may start.[^issue-984-restoration]

Baseline failure skips this reset; success still resets when discovery will find
no candidates. Failure, cancellation and deadline expiry during restoration
retire pending work. Late, duplicate or wrong completion events cannot restart
dispatch. Stop handling preserves original-file verification before cleanup, and
owned blocking work must still finish before its resources are removed.
The restoration phase belongs to the baseline metrics stage; the reported
baseline process duration remains the process duration.[^issue-984-restoration]

Restoration does not authorize writes through a shared inode. When contents and
permissions already match, reset can retain the existing file; mutation admission
must still reject a multiply linked file before writing. This preserves the
shared-inode boundary above and does not sandbox the external test command.
The [compatibility notice](../../../user/reference/compatibility.md#baseline-restoration-and-result-reuse-in-0130)
explains why pre-fix saved results also need a new fingerprint epoch.
[^issue-984-restoration]

The changed Lean model, proofs and generated corpus passed their scoped checks;
all 22 strict state-machine scenarios agree with Rust. The adapter explicitly
completes original verification when mapping a restoration stop to the model's
cleanup boundary. Core and public CLI regressions cover the gate and observed
file contamination on macOS. This model comparison does not prove filesystem
restoration, interruption of blocking I/O or native Windows/Linux behavior.
[^issue-984-restoration]

[^issue-984-restoration]: [Restoration design, transition checks and verification](../../work/maintenance/2026-10-19-issue-984-baseline-restoration.md).

[^issue-993-native]: [crates/hoimin-cli/src/workspace/disk.rs](../../../../crates/hoimin-cli/src/workspace/disk.rs).
[^issue-994-admission]: [crates/hoimin-cli/src/workspace/copy.rs](../../../../crates/hoimin-cli/src/workspace/copy.rs).

[^issue-994-controlled-metrics]: [Controlled-failure metrics and destination guards](../../../../crates/hoimin-cli/tests/metrics_destinations.rs).

## Startup janitor observations (Issue #1015)

Startup cleanup finalizes one bounded root-evidence ledger. Reclaimed roots have
an acknowledged root deletion; already-absent roots do not imply a deletion by
this janitor. Positive ordinary holds are separate from unresolved inspection,
integrity and cleanup outcomes. An acknowledged deletion remains counted when a
later unlock or verification fails, and that failure retains its diagnostic.
Nested deletion progress survives failures without changing cleanup eligibility,
capabilities, deadline checks or deferred-round scheduling.[^issue-1015-owned]

`disk.janitor` is independent of execution/delivery CleanupDisposition. Reports
include ordinary root details and failure diagnostics; retained details do not
change counts, retry eligibility or exit policy. Detail retention remains bounded
to 256 records and 4096 UTF-8 bytes per message, prioritizing failures over ordinary
holds. Normal-detail capacity loss, issue-detail capacity loss and message
truncation have separate counters. Current-run failed/deferred cleanup and
measurement failures stay visible.
[^issue-1015-report][^issue-1015-ledger]

Directory enumeration is not candidate inspection. A completed enumeration can
still select only 256 roots or postpone the wrapped cursor bucket. An interrupted
scan does not establish an exact tail size, and a cleanup deadline leaves selected
but uninspected roots explicitly uncounted as holds. Removed entries count OS
acknowledgements, including control markers and root entries; Windows may still
have delete-pending handles. No remaining-root census or freed-byte claim follows.
Recheck these boundaries when changing traversal, root selection or output policy.
The implementation evidence does not establish native Linux/Windows behavior.
[^issue-1015-owned]

[^issue-1015-owned]: [Janitor evidence and bounded cleanup](../../../../crates/hoimin-cli/src/workspace/owned.rs).
[^issue-1015-ledger]: [Bounded janitor evidence ledger](../../../../crates/hoimin-cli/src/workspace/owned/janitor.rs).
[^issue-1015-report]: [Shared report delivery](../../../../crates/hoimin-cli/src/report/mod.rs).

## Unix janitor lease ownership

A running root and its managed children share one lease guard. Dropping the
root leaves the lease locked while any managed child remains. Cleanup takes
exclusive ownership of the guard by move. The last holder explicitly unlocks
the lease because an unrelated process can inherit a copy of the open file
description across `fork`. Such a copy carries no ownership of the workspace.
If unlock fails or the process exits without running destructors, the lock
can persist until the last descriptor closes.[^managed-lease][^managed-lease-model]

Claiming a root transfers the locked lease from inspection to removal. Pending
slices within the scan retain the lock while the lease marker exists. When the
scan gives up and leaves that marker, it explicitly unlocks the lease. A later
scan can acquire the lease even if a child process still has a copy of the
original file description.[^janitor-removal-lease]

The Quint and Lean models assume the kernel unlock succeeds. Native replays
keep the owner's inherited descriptor open through the first scan. A second
child inherits the janitor's descriptor at an inspection error, a removal
error, or the removal deadline. The next scan must reclaim the preserved
root before either child exits.
The deadline replay also checks that the in-process queue holds the lock.
Namespace recovery covers a deleting root whose lease marker has already been
removed.[^janitor-removal-lease-replay][^janitor-removal-lease-model]

[^managed-lease]: [Workspace lease acquisition and release](../../../../crates/hoimin-cli/src/workspace/owned/lease.rs).
[^managed-lease-model]: [Managed lease model and release order replays](../../../../formal/quint/README.md#managed-root-lease).
[^janitor-removal-lease]: [Inspection and removal lease ownership](../../../../crates/hoimin-cli/src/workspace/owned.rs).
[^janitor-removal-lease-replay]: [Native inherited lease replays](../../../../crates/hoimin-cli/src/workspace/owned_fault_tests.rs).
[^janitor-removal-lease-model]: [Lease model and native replay scope](../../../../formal/quint/README.md#startup-janitor-inspection-lease).

# Immutable manifest handles (Issue #1007)

`WorkspaceManifest` owns one private `Arc` containing entries, directories and
logical bytes. Whole-manifest clones share metadata, and equality still compares
content. Explicit `ManifestEntry` clones retain owned-value semantics. Fresh
original-source verification continues rebuilding and comparing source content;
pointer identity grants no validation shortcut.[^perf-three-manifest]

Plans, workers and detached blocking tasks keep read-only handles alive through
their existing ownership. Metadata storage owns no root, worker slot, reservation,
charge or cleanup callback. Final handle drop releases metadata; worker cleanup
and disk accounting keep their existing authorities. `logical_bytes()` and
`WorkspacePlan::completed()` lose their Rust `const` qualifiers. This internal
source migration changes no serialized format.[^perf-three-manifest]

The [retained-heap measurements](../../work/maintenance/2026-10-20-shared-workspace-manifest/README.md)
isolate live clone/worker metadata from fixture and output allocation. They
show no multiplication of file metadata by handle count on the measured inputs.
Filesystem copying still scales with files and workers; measured materialization
times include increases and decreases. Requested heap implies neither an RSS
bound nor reduced logical copy charge. Native platform lifecycle checks remain
part of the controller's final CI validation.

[^perf-three-manifest]: [Immutable manifest storage and content comparison](../../../../crates/hoimin-cli/src/workspace/manifest.rs).

# Owned target Git commands (Issue #1032)

One runner owns each direct Git child and its local pipe readers through
completion. Dropping its waiter requests cancellation; it does not abandon the
owner. Run admission checks the existing process-start gate and original
deadline before spawning. Shutdown closes local readers, requests termination,
and retains the child across reap errors. Initial wait/output failures and
termination/reap failures remain recorded even if later cleanup succeeds.
The shell drains the runner within the existing shutdown deadline.
[^issue-1032-git-runner][^issue-1034-shell]

Standalone plan/verify target inspection uses the same ownership contract.
If a caller drops a waiter, its runtime must remain alive for cleanup to finish.
This owns direct children and local readers; it does not promise containment of
arbitrary descendants. Injected failure tests and native macOS cancellation
checks are recorded in the [Git evidence](../../work/maintenance/2026-10-20-git-report-and-runtime-boundaries/git.md);
they do not establish actual Linux/Windows backend failure behavior.
[^issue-1032-git-runner]

# Preparation shares the run deadline (Issue #1034)

Run starts its total deadline after semantic configuration validation and before
environment capture and fingerprint reads. Verify starts it after obtaining the
validated execution plan; earlier saved-plan checks and reanalysis remain
excluded. Janitor selection/deletion, setup, the first disk measurement and
execution consume that original budget. Plan and dry-run retain their existing
contracts.[^issue-1034-shell][^issue-1034-preparation]

Preparation uses the existing cancellation gate and one shutdown deadline,
anchored at the run deadline or first earlier cancellation request plus two
seconds. Handoffs, repeated requests, rollback roots and diagnostic delivery
cannot renew it. Janitor enumeration and destructive operations observe the
same stop condition within their bounded local budget. An orderly preparation
timeout returns 4 without starting a baseline or fabricating a report; real
preparation or shutdown failures return 2.[^issue-1034-preparation][^issue-1034-janitor]

A started blocking operation retains its resources until completion, even after
the caller's bounded wait expires. Late results are disposed by an owner, and
unjoined measurements retain managed roots. No immediate OS interruption or
bounded runtime destruction is promised. The [preparation evidence](../../work/maintenance/2026-10-20-git-report-and-runtime-boundaries/runtime.md)
separates controlled-clock/ownership checks from platform limits. Recheck these
conditions when moving an entry boundary, adding setup I/O, or changing stop,
cleanup or writer ownership.[^issue-1034-shell][^issue-1034-preparation]

[^issue-1032-git-runner]: [Owned Git child and pipe lifecycle](../../../../crates/hoimin-cli/src/target/git/runner.rs).
[^issue-1034-shell]: [Preparation/execution integration and regressions](../../../../crates/hoimin-cli/src/shell.rs).
[^issue-1034-preparation]: [Shared preparation deadline and blocking ownership](../../../../crates/hoimin-cli/src/shell/preparation.rs).
[^issue-1034-janitor]: [Controlled janitor selection and cleanup](../../../../crates/hoimin-cli/src/workspace/owned.rs).

# Independent worker and root-process limits (Issue #1033)

Worker parallelism and each root tree's process allowance are independent.
The machine forwards the full configured `max_processes` to each baseline and
mutant request. Its executable budget invariant bounds pending process
completions by `jobs`; it no longer compares `jobs` with `max_processes`.
No aggregate process cap is introduced.[^issue-1033-machine]

The native regression uses four roots with an allowance of one each. All roots
must reach a live-process barrier before one tries to create a child; the other
three remain alive until that root's result is observed. The assertions require
`ProcessLimit` for the offender and successful completion for its peers. Linux
counts tasks including threads, while Windows counts processes and uses the
base Python interpreter to avoid a virtual-environment launcher process.
These are test requirements, not a claim of native execution on every host;
missing Linux delegation remains an explicit skip.[^issue-1033-native-tests]

Recheck the configuration, pending-effect invariant and native tests together
when changing worker scheduling or resource-control scope. See the
[configuration boundary](selection-plan-verify.md#independent-worker-and-process-configuration-issue-1033).

[^issue-1033-machine]: [Process requests and pending-effect invariant](../../../../crates/hoimin-core/src/machine.rs).
[^issue-1033-native-tests]: [Native root-limit and isolation tests](../../../../crates/hoimin-cli/tests/process_handler.rs).


# Reset ordering and aligned output writes (Issues #1042 and #1045)

Worker entries retain the depth already checked during no-follow traversal.
Sorting compares that depth and then the native path; reverse deletion retains
the same child-before-parent order. Each entry adds one `usize` of metadata.
The component-count gate observes actual path iteration only in test builds;
production entries keep their native `PathBuf` representation.[^six-perf-worker-depth]

An aligned nonzero ring cursor completes pending writes without starting a
redundant seek. Zero logical position, skipped oversized prefixes and within-chunk
wraps retain their required seeks. Completion still follows Tokio's existing
pending-error normalization, preserving the first error's displayed diagnostic.
The collector continues draining to EOF and drops a failed sink before further
writes. Real-file tests check bytes, seek counts, required-seek failures and the
baseline error kind, OS code and text.[^six-perf-output][^six-perf-output-tests]

[^six-perf-worker-depth]: [root.rs](../../../../crates/hoimin-cli/src/workspace/root.rs).

[^six-perf-output]: [output.rs](../../../../crates/hoimin-cli/src/process/output.rs).

[^six-perf-output-tests]: [output_io_tests.rs](../../../../crates/hoimin-cli/src/process/output_io_tests.rs).

The [implementation and measurement record](../../work/maintenance/2026-10-21-analysis-and-preview-performance/README.md) separates operation gates,
retained heap, guarded elapsed observations and sampled RSS limits.[^six-perf-record]

[^six-perf-record]: [Six-issue implementation, measurements and validation](../../work/maintenance/2026-10-21-analysis-and-preview-performance/README.md).

# Individual timeout metadata and the run deadline (Issue #1012)

`resolved_mutant_timeout` records the individual cap placed on mutant process
requests. It is resolved once when the machine constructs the first request;
without a request the final summary contains null, even for a configured fixed
value. This metadata does not certify that an OS process started, nor describe
its elapsed time. The run-wide deadline may interrupt execution earlier; its
clock, interrupt behavior and outcome classification remain unchanged.[^issue-1012-machine]

The [report contract](session-report.md#resolved-individual-mutant-timeout-issue-1012)
and public CLI tests cover the display boundary and unresolved baselines.
Recheck this distinction when changing dispatch, baseline failure or global
deadline handling.[^issue-1012-cli-tests]

[^issue-1012-machine]: [Machine request and deadline handling](../../../../crates/hoimin-core/src/machine.rs).
[^issue-1012-cli-tests]: [Resolved timeout CLI regressions](../../../../crates/hoimin-cli/tests/resolved_timeout.rs).

# Finalization evidence ownership and worker moves (Issues #1051 and #1052)

`ExecutionFinalization` owns lifecycle admission, scan quiescence, cleanup
attempts/results and end-space observation. Safety is derived from canonical
process/output/monitor completion and the owned scan state. The lifecycle's
query does not clone root or diagnostic evidence, avoiding snapshots on scheduler
safety checks. An unjoined scan remains unsafe after a later successful
observation; a joined measurement error does not fabricate a byte count.[^issues-1050-finalization][^issues-1050-disk]

Actual-removal admission requires all four quiescence conditions. A separate
deferred-cleanup API records evidence without granting removal permission.
An attempt is recorded before admission and remains terminal after refusal;
pre-attempt deferral evidence does not claim that removal was tried. Normal and
outer finalization share these transitions and summary projection. Delivery-root
and report completion retain their distinct lifecycle conditions.[^issues-1050-finalization]

The shell retains the first shutdown deadline, failure precedence, resource
ownership and janitor retention. Existing fault injection exercises process,
output, monitor and measurement failures, recordless/deferred cleanup, duplicate
requests and late completion. The `ShellDiskLifecycle` production adapter remains
connected to existing Lean correspondence checks; model/proof sources and their
scope have not been expanded.[^issues-1050-shell]

Worker phase changes move candidate payloads. Identity-only operations borrow
fields and clone only necessary IDs. Apply, output and persistence effects keep
independent copies until acknowledgement; stop/reuse/finished records remain.
The allocation regression uses bounded public-transition fixtures with large and
small source texts. It measures transition allocations and additional live Rust
bytes, not sustained scheduling, persistent execution or OS RSS. Recheck ACK
ownership and failure recovery when changing those moves.[^issues-1050-machine][^issues-1050-worker-tests]

[^issues-1050-finalization]: [Finalization owner and state tests](../../../../crates/hoimin-cli/src/shell/finalization.rs).
[^issues-1050-shell]: [Normal/outer cleanup and fault injection](../../../../crates/hoimin-cli/src/shell.rs).
[^issues-1050-disk]: [Canonical allocation-free lifecycle query](../../../../crates/hoimin-core/src/disk.rs).
[^issues-1050-machine]: [Worker payload ownership and ACK transitions](../../../../crates/hoimin-core/src/machine.rs).
[^issues-1050-worker-tests]: [Bounded public-transition allocation regression](../../../../crates/hoimin-core/tests/worker_candidate_heap.rs).

# Bounded target-inspection Git capture (Issue #1054)

Each Git command retains at most 64 MiB stdout and 64 KiB stderr plus a 41-byte
truncation marker. Explicit capacity growth stays inside these capture budgets;
pipe reads additionally use two 8 KiB buffers. Stderr continues draining after
its retained prefix is full. Stdout overflow fails explicitly before changed-line
results are accepted, closes both readers, and follows owned termination/reap.
An expected output-limit failure does not poison a subsequently proven lifecycle
drain; I/O and cleanup failures remain recorded.[^issues-1054-git]

The same bounds cover scoped batches and whole-repository rename/unmerged
inspection. Legacy names identify patch semantics, not an obsolete format reader.
Valid outputs above the stdout bound now fail rather than consume unbounded heap;
there is no spool file or new setting. Selection, rename pairing and exact native
path bytes are unchanged below the limit. Tests exercise large lines, NUL-delimited
inventories, stderr flooding and owned-child cleanup; these bounds are not an
end-to-end runtime or process-RSS guarantee.[^issues-1054-git][^issues-1054-git-tests]

[^issues-1054-git]: [Git command capture and lifecycle owner](../../../../crates/hoimin-cli/src/target/git/runner.rs).
[^issues-1054-git-tests]: [Scoped and rename selection regressions](../../../../crates/hoimin-cli/tests/changed_git_scope.rs).

Current implementation and bounded verification evidence: see the change record.
[^issues-1054-evidence]

[^issues-1054-evidence]: [Implementation and validation record](../../work/maintenance/2026-10-21-git-capture-and-streaming-inputs/README.md).


# Windows root-exit generations after Issue #1067

The run job derives consumed-root completion from absence in its active
registrations. It no longer maintains a completed-UUID set or notification
interest flag. An exit packet selects the oldest registration with the same PID.
The registration keeps its owned process handle until exit is confirmed.
A packet received while the handle is unsignaled stays pending and is rechecked
by UUID on later exit observations. A zero-process packet releases all
registrations when accounting confirms it. Admissions also probe at most 16
registered handles in registration order to reclaim exits whose notifications
were missed. Each round fixes its endpoint so that new registrations cannot
extend it.
[^issues-1067-windows]

A signaled process can satisfy the exit barrier while its registration and handle
remain retained. Waiting clones the owned handle under the mutex, releases the
mutex for the native wait, then drains notifications again before deciding.
When the first drain fails, a zero-time check on the owned handle can still
confirm the exit. An unsuccessful check preserves the first drain error.
Timeout and I/O failure preserve retry ownership. Both notification drains,
stale empty-job handling, independent nested-limit classification and assigned
attachment-failure handle retention remain part of the contract. Recheck these
conditions when changing packet handling or root generation ownership.

The [implementation and native validation record](../../work/maintenance/2026-10-22-source-scope-and-snapshot-reads/README.md)
describes the earlier registry design. The
[Quint registry model](../../../../formal/quint/windows_root_exit_registry.qnt)
covers first-match selection and handle confirmation for delayed packets.

[^issues-1067-windows]: [crates/hoimin-cli/src/resource/windows.rs](../../../../crates/hoimin-cli/src/resource/windows.rs).

## Mutation source ownership (Issue #1079)

Mutation application reuses the validation context's raw hash and then its owned
source buffer. All candidate/span/location/original-text checks and replacement
encoding finish before the context is dropped and the buffer is spliced. Existing
writable-reopen checks still precede truncation and writes. Constructor failure
retains hash-mismatch precedence through an exceptional raw-hash check.
Contract builds retain an independent original body for prefix/suffix evidence;
normal builds do not retain a second whole mutated body.[^issue-1079-source]

[^issue-1079-source]: [Validated mutation application](../../../../crates/hoimin-cli/src/workspace/mutation.rs).

## Finite worker mutation input (Issue #1082)

The opened mutation descriptor must match its manifest's expected size before
body allocation. A borrowed SnapshotReader consumes that length plus at most one
growth-probe byte and rejects shortening. Typed length-change failures become
mutation hash mismatch; unrelated I/O and fallible reservation errors remain I/O.
This happens before writable reopen, permissions or content changes. The normal
one-buffer/one-hash path and independent contract evidence remain.[^issue-1082-read][^issue-1082-finite]

This finite byte budget does not bound filesystem I/O time or promise a coherent
snapshot under arbitrary concurrent in-place writes. No fixed cap is imposed on
valid stable source files.[^issue-1082-finite]

[^issue-1082-read]: [Mutation descriptor admission](../../../../crates/hoimin-cli/src/workspace/root.rs).
[^issue-1082-finite]: [Shared finite descriptor reader](../../../../crates/hoimin-cli/src/finite_file.rs).


## Native Windows workspace verification

Windows writes validate the retained parent before treating an absent final entry as safe to create. The native implementation retains pinned sharing policy and exact-object deletion authority. Inspection-only handles do not substitute for deletion capabilities, and transferring an owner capability twice fails closed when its deletion pin is absent.[^windows-workspace-repair]

The follow-up reproduced and resolved all 29 previously recorded Windows failures. Fixture observations retain the lock-owning handle and verify that the named entry still has its identity. The final native Windows run at source commit `ca1db19d02acd7617c8271cf631ad96d67e6c664` passed 17,424 tests with no failures and 45 existing ignores across the all-features workspace, including contracts. No skip was added by that follow-up. Unix runtime execution and AppContainer publication are not established by this native-host result.[^windows-workspace-repair]

[^windows-workspace-repair]: [Implementation and verification record](../../work/reports/2026-11-20-windows-workspace-failures.md).

## Reduce output directory preparation

Dropping the wait aborts queued preparation and signals a running worker to
stop at its next checkpoint. A blocking worker retains a ready result until
publication, abandonment, or the cutoff. On Linux and macOS, it checks that it
still owns the staged sibling before removing it. The worker handles abandonment
through Tokio shutdown and removes an expired result even while the waiter
remains parked.[^reduce-output-directory-admission][^reduce-output-directory-worker]

Quint and Lean track admission and cleanup ownership. Native replays hold the
blocking queue through a dropped wait, check unread-result cleanup during Tokio
shutdown, and confirm cutoff cleanup before the parked waiter polls again. The
replays cover a live process. On Linux and macOS, the publication model assumes
control of the staging name between its identity check and exclusive rename.[^reduce-output-directory-model]

[^reduce-output-directory-admission]: [Output preparation, cancellation, and publication](../../../../crates/hoimin-cli/src/reduce/artifacts.rs).
[^reduce-output-directory-worker]: [Prepared directory worker and native cleanup](../../../../crates/hoimin-cli/src/reduce/output_directory.rs).
[^reduce-output-directory-model]: [Output directory model and replay scope](../../../../formal/quint/README.md#reduce-output-directory-setup).

## Reduce candidate preparation wait

The candidate worker owns immutable inputs and private output bytes. Dropping
the runner's wait prevents queued work from calling the preparation callback.
An admitted operation can finish. The next checkpoint tests the receiver and
deadline before admitting more work. The input implementation places those
checks between source operations and hash chunks.[^reduce-candidate-preparation-wait][^reduce-candidate-preparation-checkpoints]

Quint separates admitted work from the next checkpoint. Lean checks the
deadline and abandonment conditions and the decision's stability after a late
result. Rust replays use a controlled runner callback to check queue admission,
the next checkpoint, expiry while the waiter is parked, and disposal of a
ready result when the waiter is dropped.[^reduce-candidate-preparation-model]

[^reduce-candidate-preparation-wait]: [Candidate wait and checkpoint predicate](../../../../crates/hoimin-cli/src/reduce/runner_trial.rs).
[^reduce-candidate-preparation-checkpoints]: [Candidate generation and hashing checkpoints](../../../../crates/hoimin-cli/src/reduce/input.rs).
[^reduce-candidate-preparation-model]: [Models and native replay scope](../../../../formal/quint/README.md#reduce-candidate-preparation).

## Reduce trial preparation ownership

Trial preparation temporarily takes exclusive ownership of the managed worker.
Dropping the wait aborts the queued reset or signals an active worker at its
next checkpoint. An already admitted edit may finish. The runner retains the
task's join handle. Final artifact admission and root cleanup require the join
to complete. A worker panic releases its managed handles and may leave part of
an edit inside the execution root. The runner can reclaim that root after
observing the join. An attached wait reports the preparation failure if it
observes the panic before a stop.[^reduce-trial-preparation-wait][^reduce-trial-preparation-replay]

Quint checks the reset and edit checkpoints for a two-edit workload. Lean
proves that dropping the wait preserves the modeled owner and closes new
admission. Both distinguish a worker that has panicked from a worker whose
failed join has been observed. Native replays inject a panic during the first
edit with the wait attached or dropped. They check that the trial stays
unlaunched and that root cleanup and final report delivery can proceed after
the join.[^reduce-trial-preparation-model][^reduce-trial-preparation-replay]

[^reduce-trial-preparation-wait]: [Trial preparation wait and owned join](../../../../crates/hoimin-cli/src/reduce/runner_trial.rs).
[^reduce-trial-preparation-replay]: [Native trial preparation replays](../../../../crates/hoimin-cli/src/reduce/runner_tests.rs).
[^reduce-trial-preparation-model]: [Trial preparation model and replay scope](../../../../formal/quint/README.md#reduce-trial-preparation-ownership).

## Reduce trial output capacity scans

The trial worker checks the current and projected footprint against the same
pre-copy reading. The session gates the copy on that reading and on the running
stop checks. After the copy, the live disk monitor must accept the staged
footprint before the worker checks it again. Only accepted staging can proceed
to publication.[^reduce-trial-output-scans]

The session can stop waiting while the capacity scan or discard remains active.
It then retains the worker's ownership of the spool and staging work until
shutdown joins them. Unconfirmed work blocks final artifact admission and
workspace reclamation. An already started filesystem operation can outlive the
waiter.[^reduce-trial-output-scans]

The worker requests a permit before copying and another before its post-copy
scan. The second permit requires a successful live monitor sample. Dropping
the wait closes an unanswered permit. The post-copy worker can then discard
its staged file while the monitor is still measuring. Root reclamation waits
for both owners to settle.[^reduce-trial-output-permits][^reduce-trial-output-permit-model]

The Quint capacity-scan model covers stop precedence, late replies, and cleanup
admission. Lean proves acceptance and reclamation conditions for the model.
Rust replays hold filesystem scans before and after copying and observe the
deadline, interrupt, and eventual cleanup. Recheck this correspondence if the
copy permit, disk monitor request, or staging ownership changes.[^reduce-trial-output-models]

Once `reduce` has recorded a published trial, spool deletion can fail or
outlive the session's wait without revoking that observation. The unlink uses
the retained spool directory capability. Root cleanup and final artifact
admission wait for the worker to settle. The spool model starts at observation
commit and checks the stop and join conditions at that boundary. Rust replays
hold an unlink under a deadline and interrupt.[^reduce-trial-output-scans][^reduce-trial-output-models]

[^reduce-trial-output-scans]: [Trial output worker, admission, and discard](../../../../crates/hoimin-cli/src/reduce/runner_output.rs).
[^reduce-trial-output-models]: [Execution-output publication model and replay scope](../../../../formal/quint/README.md#reduce-execution-output-publication).
[^reduce-trial-output-permits]: [Trial output permit handoff](../../../../crates/hoimin-cli/src/reduce/runner_output.rs).
[^reduce-trial-output-permit-model]: [Permit model and native replay scope](../../../../formal/quint/README.md#reduce-execution-output-publication).

## Reduce trial publication after a stop

The publication worker owns staging cleanup and the receipt for installing
the final execution output name. A run can stop waiting before the worker
returns. The shutdown join records a successful publication once and keeps
the original stop. A collision preserves the other file and leaves the
observation absent. A pending receipt or unresolved staging cleanup blocks
root reclamation and final artifact admission.[^reduce-trial-publication]

The worker checks for a stop before the native operation that installs the
final name. A hard-link fallback repeats the check after an exclusive rename
is rejected as unsupported.[^reduce-trial-publication-admission]

Quint models late success, a collision, a stop while the worker is queued or
preparing, and the gate on finalization. Rust replays pause the worker on
both sides of admission and verify whether the observation is recorded.[^reduce-trial-publication-model]

[^reduce-trial-publication]: [Trial publication worker and receipt handling](../../../../crates/hoimin-cli/src/reduce/runner_trial_publication.rs).
[^reduce-trial-publication-admission]: [Native publication checkpoints](../../../../crates/hoimin-cli/src/reduce/artifacts.rs).
[^reduce-trial-publication-model]: [Quint trial publication model](../../../../formal/quint/reduce_trial_publication.qnt).

## Reduce final read-only work

Final integrity checks and artifact rendering share a worker wait. Dropping the
wait cancels queued work and signals any running worker to stop at its next
checkpoint. An operation already past its last checkpoint can finish. These
workers hold no publication capability, and a late result has no waiter to
accept it.[^reduce-final-read-wait]

The Quint model checks cancellation before worker entry, at a running
checkpoint, and after the last checkpoint. Rust replays exercise the queued
cancellation and the running checkpoint using a controlled blocking queue and
a renderer.[^reduce-final-read-model]

[^reduce-final-read-wait]: [Shared wait for final read-only work](../../../../crates/hoimin-cli/src/reduce/runner.rs).
[^reduce-final-read-model]: [Quint final read-only worker model](../../../../formal/quint/reduce_final_read_wait.qnt).

## Reduce final staging after runtime shutdown

A ready staging receipt holds a temporary file until the waiter claims it within
the finalization cutoff. Dropping an unread receipt sends it to the artifact
directory's blocking cleanup worker. The worker can remove the file after Tokio
shuts down. A retained waiter joins the cleanup and observes its result before
the runner can admit another final artifact.[^reduce-final-staging-receipt][^reduce-final-staging-wait]

Quint checks that shutdown leaves cleanup with the worker, and Lean proves the
same ownership rule in its receipt model. Rust replays check that an unread
receipt leaves no staging file or final name and that cleanup runs off the
waiter thread, with Tokio active and during shutdown. The replays end within a
live process and use a working filesystem.[^reduce-final-staging-model][^reduce-final-staging-wait]

[^reduce-final-staging-receipt]: [Staging receipt and cleanup worker](../../../../crates/hoimin-cli/src/reduce/artifacts.rs).
[^reduce-final-staging-wait]: [Final staging wait and native replays](../../../../crates/hoimin-cli/src/reduce/runner_output.rs).
[^reduce-final-staging-model]: [Quint and Lean staging model scope](../../../../formal/quint/README.md#reduce-final-artifact-staging).

### Confirmation after a staging failure

A discard error or a lost staging task result leaves the runner with
unresolved artifact work. Final artifact admission and root reclamation both
require that work to settle with confirmed cleanup. Repeating a join after a
terminal failure returns the stored diagnostic. An observation timeout leaves
the pending handle available for a later join.[^reduce-staging-confirmation][^reduce-staging-confirmation-gates]

The staging confirmation models assume other root owners have settled. Rust
replays exercise the report and reclamation gates, including a worker panic
that leaves an actual staging file after an injected unlink failure. The
timeout replay gives the join helper a fresh cutoff for its second
attempt.[^reduce-staging-confirmation-model]

[^reduce-staging-confirmation]: [Staging and settlement evidence](../../../../crates/hoimin-cli/src/reduce/runner_output.rs).
[^reduce-staging-confirmation-gates]: [Root reclamation and final artifact admission](../../../../crates/hoimin-cli/src/reduce/runner.rs).
[^reduce-staging-confirmation-model]: [Staging confirmation model and replays](../../../../formal/quint/README.md#staging-confirmation-after-failure).

## Reduce final publication after a stop

Final publication accepts the filesystem operation within the shared shutdown
cutoff. The session stops waiting at that cutoff or upon the first interrupt.
When report publication was admitted and its result is unconfirmed, the session
keeps the diff it may reference. An unconfirmed diff causes the session to
withhold the report. A confirmed report failure permits the session to roll back
its own diff within the remaining time. The original exit code takes precedence.
The Quint model checks these rules when the worker stops before admission,
finishes late, or encounters a collision.[^reduce-final-publication][^reduce-final-publication-model]

When final-name installation succeeds and removal of its staging alias fails,
the session reports the cleanup error and preserves the installed artifacts.
A report can still reference a diff with a staging cleanup error, and a setup
report keeps the primary exit code.[^reduce-final-publication-cleanup]

[^reduce-final-publication]: [Final publication admission and receipt handling](../../../../crates/hoimin-cli/src/reduce/final_publication.rs).
[^reduce-final-publication-model]: [Quint final publication model](../../../../formal/quint/reduce_final_publication.qnt).
[^reduce-final-publication-cleanup]: [Final report and diff receipt handling](../../../../crates/hoimin-cli/src/reduce/session.rs).
