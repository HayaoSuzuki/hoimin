//! One lease per active worker. A lease becomes reusable only after a
//! supervised test completes. Its next admission always starts with reset.
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use camino::Utf8PathBuf;
use hoimin_core::{CommandArg, EffectFailed, EffectId, ProcessFinished, ProcessTermination};
use tokio::time::Instant;
use uuid::Uuid;

use super::{Cleanup, ExecutionContext, ProcessHandler, ProcessRequest};
use crate::environment_config::Hooks;
use crate::workspace::CommandEnvironment;

#[derive(Debug, PartialEq, Eq)]
enum LeaseState {
    Reserved,
    NeedsReset,
    Quarantined,
}

#[derive(Debug)]
struct Lease {
    name: String,
    destroy: ProcessRequest,
    state: LeaseState,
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
    shutdown: tokio::sync::Mutex<()>,
}

impl ProcessHandler {
    pub(crate) fn with_environments(mut self, root: Utf8PathBuf, hooks: Option<Hooks>) -> Self {
        self.environments = hooks.map(|hooks| {
            Arc::new(Pool {
                root,
                hooks,
                registry: Mutex::default(),
                shutdown: tokio::sync::Mutex::new(()),
            })
        });
        self
    }
}

impl Pool {
    fn hook(&self, test: &ProcessRequest, argv: &[CommandArg], name: &str) -> ProcessRequest {
        let mut hook = test.clone();
        let run_id = match &test.process.context {
            ExecutionContext::Baseline(c) => &c.run_id,
            ExecutionContext::Mutant(c) => &c.run_id,
            ExecutionContext::Probe(_) => unreachable!("probes have no worker"),
        };
        // Use project code and the original import path, never a mutated hook.
        let mut environment = CommandEnvironment {
            cwd: test.process.cwd.clone(),
            env: std::env::vars_os().collect(),
        };
        environment.set_execution_metadata(run_id, None);
        environment
            .env
            .insert("HOIMIN_ENVIRONMENT_ID".into(), name.into());
        environment.cwd.clone_from(&self.root);
        hook.process.cwd.clone_from(&self.root);
        hook.process.argv = argv.to_vec();
        hook.process.limits.timeout = self.hooks.timeout;
        hook.process.limits.max_output_bytes = 0;
        hook.with_environment(environment)
    }

    fn reserve(&self, worker: u32, test: &ProcessRequest) -> Result<(String, bool), EffectFailed> {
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
            return Ok((lease.name.clone(), false));
        }
        let name = format!("h{}", Uuid::new_v4().simple());
        // A partial create also owes a destroy. Keep ownership through cancellation.
        let destroy = self.hook(test, &self.hooks.destroy, &name);
        leases.insert(
            worker,
            Lease {
                name: name.clone(),
                destroy,
                state: LeaseState::Reserved,
            },
        );
        Ok((name, true))
    }

    pub(super) async fn run(
        &self,
        handler: &ProcessHandler,
        worker: u32,
        test: ProcessRequest,
    ) -> Result<ProcessFinished, EffectFailed> {
        let (name, first) = self.reserve(worker, &test)?;
        let result = self.execute(handler, test, name, first).await;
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
        name: String,
        first: bool,
    ) -> Result<ProcessFinished, EffectFailed> {
        let (phase, command) = if first {
            ("environment.create", &self.hooks.create)
        } else {
            ("environment.reset", &self.hooks.reset)
        };
        let request = self.hook(&test, command, &name);
        let id = test.process.id;
        check_hook(id, handler.run_owned(request).await, phase, &name)?;
        test.environment
            .as_mut()
            .expect("worker command environment")
            .env
            .insert("HOIMIN_ENVIRONMENT_ID".into(), name.clone().into());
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

    /// Stop reservations even if the deadline expires before children settle.
    pub(super) async fn seal(
        &self,
        deadline: Instant,
    ) -> Result<tokio::sync::MutexGuard<'_, ()>, tokio::time::error::Elapsed> {
        self.registry.lock().expect("environment pool").sealed = true;
        tokio::time::timeout_at(deadline, self.shutdown.lock()).await
    }

    pub(super) fn deferred(&self) -> Vec<String> {
        self.registry
            .lock()
            .expect("environment pool")
            .leases
            .values()
            .map(|lease| {
                format!(
                    "environment.destroy: {} deferred, process drain unconfirmed",
                    lease.name
                )
            })
            .collect()
    }

    pub(super) async fn destroy(&self, cleanup: Cleanup<'_>) -> Vec<String> {
        let leases = std::mem::take(&mut self.registry.lock().expect("environment pool").leases);
        let mut tasks = tokio::task::JoinSet::new();
        let mut pending = BTreeMap::new();
        for (worker, lease) in leases {
            pending.insert(worker, lease.name.clone());
            let id = lease.destroy.process.id;
            let task = cleanup.register(lease.destroy);
            tasks.spawn(async move {
                (
                    worker,
                    check_hook(id, task.await, "environment.destroy", &lease.name),
                )
            });
        }
        let mut errors = Vec::new();
        while let Ok(Some(result)) =
            tokio::time::timeout_at(cleanup.deadline, tasks.join_next()).await
        {
            match result {
                Ok((worker, outcome)) => {
                    pending.remove(&worker);
                    if let Err(error) = outcome {
                        errors.push(error.failure.message());
                    }
                }
                Err(error) => errors.push(format!("destroy task failed: {error}")),
            }
        }
        // Detached supervisors retain their active counters until completion.
        tasks.detach_all();
        errors.extend(
            pending
                .into_values()
                .map(|name| format!("{name}: destroy unconfirmed")),
        );
        errors.sort();
        errors
    }
}

fn check_hook(
    id: EffectId,
    outcome: Result<ProcessFinished, EffectFailed>,
    phase: &str,
    name: &str,
) -> Result<(), EffectFailed> {
    let detail = match outcome {
        Ok(result)
            if result.termination == ProcessTermination::Exit(0)
                && result.output_state.is_complete() =>
        {
            return Ok(());
        }
        Ok(result) => format!("{:?}, output {:?}", result.termination, result.output_state),
        Err(error) => format!("{}: {}", error.failure.code(), error.failure.message()),
    };
    Err(EffectFailed::other(
        id,
        phase,
        format!("{phase} for {name}: {detail}"),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::resource::{PortableBackend, ResourceBackend};
    use hoimin_core::{BaselineContext, ProcessLimits, RunProcess};
    use std::time::Duration;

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
        let (id, _) = pool.reserve(0, &request).unwrap();
        let pending = handler.register_run(request.clone());
        let report = handler.clone().drain_for_shutdown(Duration::ZERO).await;
        assert!(!report.all_reaped);
        assert!(report.environment_errors[0].contains("deferred"));
        assert!(pool.reserve(1, &request).is_err());
        drop(pending);
        let report = handler.drain_for_shutdown(Duration::from_secs(3)).await;
        assert_eq!(report.environment_errors.len(), 1);
        assert!(report.environment_errors[0].contains(&id));
        assert!(!report.environment_errors[0].contains("deferred"));
        let again = handler.drain_for_shutdown(Duration::from_secs(3)).await;
        assert_eq!(again.environment_errors, Vec::<String>::new());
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
            assert!(report.environment_errors[0].contains("deferred"));
        }
    }
}
