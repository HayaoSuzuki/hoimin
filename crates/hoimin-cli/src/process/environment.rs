//! One lease per active worker. A lease becomes reusable only after a
//! supervised test completes. Its next admission always starts with reset.
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use camino::Utf8PathBuf;
use hoimin_core::{
    CommandArg, EffectFailed, EffectFailure, EffectId, ProcessFinished, ProcessOutputState,
    ProcessTermination, RunProcess,
};
use tokio::time::Instant;
use uuid::Uuid;

use super::{
    Cleanup, CleanupOutcome, ExecutionContext, ProcessDrainReport, ProcessHandler, ProcessRequest,
};
use crate::environment_config::Hooks;
use crate::workspace::CommandEnvironment;

#[derive(Debug, PartialEq, Eq)]
enum LeaseState {
    Reserved,
    NeedsReset,
    Quarantined,
}

/// One unresolved release, identified by its opaque `HOIMIN_ENVIRONMENT_ID`.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct EnvironmentIssue {
    pub id: String,
    pub kind: DisposalIssue,
}

/// Only Deferred permits a later attempt. Retain both pieces of process
/// evidence even if incomplete output prevents accepting the exit status.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum DisposalIssue {
    /// The command has not been submitted or expired before spawn.
    Deferred,
    /// No receipt is available yet. The command may already have started.
    AwaitingReceipt,
    /// A complete receipt with a nonzero exit status.
    Failed(i32),
    Unconfirmed {
        termination: ProcessTermination,
        output: ProcessOutputState,
    },
    /// Supervision failed without returning a process receipt.
    Supervisor(Box<EffectFailure>),
}

/// Creation, reset and destruction all require the same positive receipt.
fn hook_succeeded(termination: ProcessTermination, output: ProcessOutputState) -> bool {
    termination == ProcessTermination::Exit(0) && output.is_complete()
}

impl DisposalIssue {
    fn from_receipt(termination: ProcessTermination, output: ProcessOutputState) -> Option<Self> {
        if hook_succeeded(termination, output) {
            return None;
        }
        match (termination, output) {
            (ProcessTermination::Exit(code), ProcessOutputState::Complete) => {
                Some(Self::Failed(code))
            }
            _ => Some(Self::Unconfirmed {
                termination,
                output,
            }),
        }
    }
}

/// A pending command is the only authority to submit destruction. Move it
/// out before submission. Without a receipt, even an interrupted supervisor
/// leaves a visible, non-retryable obligation.
#[derive(Debug)]
enum Disposal {
    Pending(Box<ProcessRequest>),
    /// None records confirmed removal. No submitted state carries a command.
    Submitted(Option<DisposalIssue>),
}

#[derive(Debug)]
struct Lease {
    name: String,
    disposal: Disposal,
    state: LeaseState,
}

/// The lease history selects the command and its failure code together.
/// Only the reservation can authorize binding the test to this resource.
struct Reservation<'a> {
    name: String,
    command: &'a [CommandArg],
    phase: &'static str,
}

impl Reservation<'_> {
    fn check(
        &self,
        id: EffectId,
        outcome: Result<ProcessFinished, EffectFailed>,
    ) -> Result<(), EffectFailed> {
        let detail = match outcome {
            Ok(result) if hook_succeeded(result.termination, result.output_state) => return Ok(()),
            Ok(result) => format!("{:?}, output {:?}", result.termination, result.output_state),
            Err(error) => format!("{}: {}", error.failure.code(), error.failure.message()),
        };
        Err(EffectFailed::other(
            id,
            self.phase,
            format!("{} for {}: {detail}", self.phase, self.name),
        ))
    }
}

#[derive(Debug, Default)]
struct Registry {
    sealed: bool,
    leases: BTreeMap<u32, Lease>,
}

#[derive(Debug)]
pub(super) struct Pool {
    root: Utf8PathBuf,
    hooks: Hooks,
    registry: Mutex<Registry>,
    shutdown_owner: tokio::sync::Mutex<()>,
}

impl ProcessHandler {
    pub(crate) fn with_environments(mut self, root: Utf8PathBuf, hooks: Option<Hooks>) -> Self {
        self.environments = hooks.map(|hooks| {
            Arc::new(Pool {
                root,
                hooks,
                registry: Mutex::default(),
                shutdown_owner: tokio::sync::Mutex::new(()),
            })
        });
        self
    }
}

impl Pool {
    fn hook(&self, test: &ProcessRequest, argv: &[CommandArg], name: &str) -> ProcessRequest {
        let run_id = match &test.process.context {
            ExecutionContext::Baseline(c) => &c.run_id,
            ExecutionContext::Mutant(c) => &c.run_id,
            ExecutionContext::Probe(_) | ExecutionContext::EnvironmentHook => {
                unreachable!("only tests can acquire a lease")
            }
        };
        let environment = CommandEnvironment::for_hook(&self.root, &test.process.cwd, run_id, name);
        // Share admission and resource limits with the initiating test.
        // Cleanup replaces admission with its independent shutdown budget.
        let mut limits = test.process.limits;
        limits.timeout = self.hooks.timeout;
        limits.max_output_bytes = 0;
        ProcessRequest {
            process: RunProcess {
                id: test.process.id,
                context: ExecutionContext::EnvironmentHook,
                argv: argv.to_vec(),
                cwd: environment.cwd,
                limits,
            },
            environment: Some(environment.env),
            cancellation: test.cancellation.clone(),
            start_gate: test.start_gate.clone(),
            run_deadline: test.run_deadline,
            output_budget: test.output_budget.clone(),
        }
    }

    fn reserve(&self, worker: u32, test: &ProcessRequest) -> Result<Reservation<'_>, EffectFailed> {
        let mut pool = self.registry.lock().expect("environment pool");
        let unavailable = || {
            EffectFailed::other(
                test.process.id,
                "environment.unavailable",
                format!("worker {worker} has no reusable environment"),
            )
        };
        if pool.sealed {
            return Err(unavailable());
        }
        let leases = &mut pool.leases;
        if let Some(lease) = leases.get_mut(&worker) {
            if lease.state != LeaseState::NeedsReset {
                return Err(unavailable());
            }
            lease.state = LeaseState::Reserved;
            return Ok(Reservation {
                name: lease.name.clone(),
                command: &self.hooks.reset,
                phase: "environment.reset",
            });
        }
        let name = format!("h{}", Uuid::new_v4().simple());
        // A partial create also owes a destroy. Keep ownership through cancellation.
        let destroy = self.hook(test, &self.hooks.destroy, &name);
        leases.insert(
            worker,
            Lease {
                name: name.clone(),
                disposal: Disposal::Pending(Box::new(destroy)),
                state: LeaseState::Reserved,
            },
        );
        Ok(Reservation {
            name,
            command: &self.hooks.create,
            phase: "environment.create",
        })
    }

    pub(super) async fn run(
        &self,
        handler: &ProcessHandler,
        worker: u32,
        test: ProcessRequest,
    ) -> Result<ProcessFinished, EffectFailed> {
        let reservation = self.reserve(worker, &test)?;
        let result = self.execute(handler, test, reservation).await;
        let state = match &result {
            Ok(done) if done.termination != ProcessTermination::Cancelled => LeaseState::NeedsReset,
            _ => LeaseState::Quarantined,
        };
        self.registry
            .lock()
            .expect("environment pool")
            .leases
            .get_mut(&worker)
            .expect("registered lifecycle retains the lease")
            .state = state;
        result
    }

    async fn execute(
        &self,
        handler: &ProcessHandler,
        mut test: ProcessRequest,
        reservation: Reservation<'_>,
    ) -> Result<ProcessFinished, EffectFailed> {
        let request = self.hook(&test, reservation.command, &reservation.name);
        let id = test.process.id;
        reservation.check(id, handler.run_owned(request).await)?;
        let name = reservation.name;
        CommandEnvironment::bind_environment(
            test.environment
                .as_mut()
                .expect("worker command environment"),
            &name,
        );
        // run_owned checks the same admission gate and deadline again.
        let result = handler.run_owned(test).await?;
        if !handler.confirmed_completion(&result) {
            return Err(EffectFailed::other(
                id,
                "environment.drain",
                format!("{name}: cannot confirm test process shutdown"),
            ));
        }
        Ok(result)
    }

    /// Seal once across clones. Serialize authorization, registration and
    /// backend release so a second observer cannot close an idle backend
    /// between the first observer's proof and its cleanup registration.
    pub(super) async fn shutdown(
        self: &Arc<Self>,
        handler: &ProcessHandler,
        deadline: Instant,
    ) -> ProcessDrainReport {
        self.registry.lock().expect("environment pool").sealed = true;
        let Ok(_owner) = tokio::time::timeout_at(deadline, self.shutdown_owner.lock()).await else {
            return ProcessDrainReport {
                environment_errors: self.errors(),
                ..ProcessDrainReport::default()
            };
        };
        let mut report = match handler.authorize_cleanup(deadline).await {
            Ok(cleanup) => {
                self.submit_pending(&cleanup);
                handler.finish_shutdown(deadline).await
            }
            Err(report) => report,
        };
        report.environment_errors = self.errors();
        report
    }

    fn submit_pending(self: &Arc<Self>, cleanup: &Cleanup<'_>) {
        let mut registry = self.registry.lock().expect("environment pool");
        for (&worker, lease) in &mut registry.leases {
            if !matches!(lease.disposal, Disposal::Pending(_)) {
                continue;
            }
            let Disposal::Pending(request) = std::mem::replace(
                &mut lease.disposal,
                Disposal::Submitted(Some(DisposalIssue::AwaitingReceipt)),
            ) else {
                unreachable!("pending while holding the registry lock")
            };
            let pool = Arc::clone(self);
            cleanup.submit(request, move |outcome| {
                let mut registry = pool.registry.lock().expect("environment pool");
                let lease = registry.leases.get_mut(&worker).expect("retained lease");
                lease.disposal = match outcome {
                    CleanupOutcome::Deferred(request) => Disposal::Pending(request),
                    CleanupOutcome::Finished(Ok(done)) => Disposal::Submitted(
                        DisposalIssue::from_receipt(done.termination, done.output_state),
                    ),
                    CleanupOutcome::Finished(Err(error)) => Disposal::Submitted(Some(
                        DisposalIssue::Supervisor(Box::new(error.failure)),
                    )),
                };
            });
        }
    }

    fn errors(&self) -> Vec<EnvironmentIssue> {
        self.registry
            .lock()
            .expect("environment pool")
            .leases
            .values()
            .filter_map(|lease| {
                let kind = match &lease.disposal {
                    Disposal::Pending(_) => DisposalIssue::Deferred,
                    Disposal::Submitted(issue) => issue.clone()?,
                };
                Some(EnvironmentIssue {
                    id: lease.name.clone(),
                    kind,
                })
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    mod disposal;
    use super::*;
    use crate::resource::{PortableBackend, ResourceBackend};
    use hoimin_core::{BaselineContext, ProcessLimits, RunProcess};
    use std::time::Duration;

    impl ProcessHandler {
        /// Inspect retained obligations after the shell has joined the cleanup tasks.
        pub(crate) fn settled_environment_ids(&self) -> Option<Vec<String>> {
            let pool = self.environments.as_ref()?;
            let registry = pool.registry.lock().unwrap();
            assert!(registry.sealed);
            Some(
                registry
                    .leases
                    .values()
                    .map(|lease| {
                        assert!(matches!(lease.disposal, Disposal::Submitted(None)));
                        lease.name.clone()
                    })
                    .collect(),
            )
        }
    }

    // A missing destroy executable distinguishes an attempted cleanup from a
    // deferral without relying on the timing of a real process.
    fn setup() -> (tempfile::TempDir, ProcessHandler, ProcessRequest) {
        let temp = tempfile::tempdir().unwrap();
        let root = Utf8PathBuf::from_path_buf(temp.path().to_owned()).unwrap();
        let argv = vec![crate::cli::command_arg(
            &root.join("missing").into_std_path_buf().into_os_string(),
        )];
        let hooks = Hooks {
            create: argv.clone(),
            reset: argv.clone(),
            destroy: argv.clone(),
            timeout: Duration::from_secs(1),
        };
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            root.join("out"),
        )
        .with_environments(root.clone(), Some(hooks));
        let request = ProcessRequest::from(RunProcess {
            id: EffectId(1),
            context: BaselineContext {
                worker: 0,
                run_id: "run".into(),
            },
            argv,
            cwd: root,
            limits: ProcessLimits {
                timeout: Duration::from_secs(1),
                max_output_bytes: 1024,
                max_memory_bytes: 256 * 1024 * 1024,
                max_processes: 8,
            },
        });
        (temp, handler, request)
    }

    #[tokio::test]
    async fn shutdown_seals_before_waiting_and_retries_deferred_cleanup_once() {
        let (_temp, handler, request) = setup();
        let pool = handler.environments.as_ref().unwrap();
        let id = pool.reserve(0, &request).unwrap().name;
        let pending = handler.register_run(request.clone());
        let report = handler.clone().drain_for_shutdown(Duration::ZERO).await;
        assert!(!report.all_reaped);
        assert_eq!(report.environment_errors[0].kind, DisposalIssue::Deferred);
        assert!(pool.reserve(1, &request).is_err());
        drop(pending);
        let report = handler.drain_for_shutdown(Duration::from_secs(3)).await;
        assert_eq!(report.environment_errors.len(), 1);
        assert_eq!(report.environment_errors[0].id, id);
        assert!(matches!(
            report.environment_errors[0].kind,
            DisposalIssue::Supervisor(_)
        ));
        let again = handler.drain_for_shutdown(Duration::from_secs(3)).await;
        assert_eq!(again.environment_errors, report.environment_errors);
        assert!(pool.reserve(0, &request).is_err());
    }

    #[rstest::rstest]
    #[tokio::test]
    async fn missing_evidence_never_authorizes_destruction(#[values(true, false)] lost_reap: bool) {
        let (_temp, handler, request) = setup();
        let pool = handler.environments.as_ref().unwrap();
        pool.reserve(0, &request).unwrap();
        if lost_reap {
            handler.inject_process_reap_failure();
        } else {
            handler
                .output_drain_failed
                .store(true, std::sync::atomic::Ordering::Release);
        }
        for _ in 0..2 {
            let report = handler.drain_for_shutdown(Duration::from_secs(1)).await;
            assert_eq!(report.all_reaped, !lost_reap);
            assert_eq!(report.output_drains_joined, lost_reap);
            assert_eq!(report.environment_errors[0].kind, DisposalIssue::Deferred);
        }
    }
}
