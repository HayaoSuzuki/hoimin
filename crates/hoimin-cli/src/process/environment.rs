//! One lease per active worker. A lease becomes reusable only after a
//! supervised test completes. Its next admission always starts with reset.
use std::collections::BTreeMap;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

use camino::Utf8PathBuf;
use hoimin_core::{CommandArg, EffectFailed, ProcessFinished, ProcessTermination};
use tokio::time::Instant;
use uuid::Uuid;

use super::{ActiveCounter, ExecutionContext, ProcessCancellation, ProcessHandler, ProcessRequest};
use crate::environment_config::Hooks;
use crate::workspace::CommandEnvironment;

#[derive(Debug)]
struct Lease {
    name: String,
    destroy: ProcessRequest,
    reusable: bool,
}

#[derive(Debug)]
pub(super) struct Pool {
    root: Utf8PathBuf,
    hooks: Hooks,
    // None seals the pool before the first destroy, including on fallback drain.
    leases: Mutex<Option<BTreeMap<u32, Lease>>>,
}

impl ProcessHandler {
    pub(crate) fn with_environments(mut self, root: Utf8PathBuf, hooks: Option<Hooks>) -> Self {
        self.environments = hooks.map(|hooks| {
            Arc::new(Pool {
                root,
                hooks,
                leases: Mutex::new(Some(BTreeMap::new())),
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
        let mut pool = self.leases.lock().expect("environment pool");
        let unavailable = || {
            EffectFailed::other(
                test.process.id,
                "environment.unavailable",
                format!("worker {worker} has no reusable environment"),
            )
        };
        let leases = pool.as_mut().ok_or_else(unavailable)?;
        if let Some(lease) = leases.get_mut(&worker) {
            if !std::mem::take(&mut lease.reusable) {
                return Err(unavailable());
            }
            return Ok((lease.name.clone(), false));
        }
        let name = format!("h{}", Uuid::new_v4().simple());
        // A partial create also owes a destroy. Keep ownership through cancellation.
        let mut destroy = self.hook(test, &self.hooks.destroy, &name);
        destroy.cancellation = ProcessCancellation::new();
        destroy.start_gate = None;
        leases.insert(
            worker,
            Lease {
                name: name.clone(),
                destroy,
                reusable: false,
            },
        );
        Ok((name, true))
    }

    pub(super) async fn run(
        &self,
        handler: &ProcessHandler,
        worker: u32,
        mut test: ProcessRequest,
    ) -> Result<ProcessFinished, EffectFailed> {
        let (name, first) = self.reserve(worker, &test)?;
        let (phase, command) = if first {
            ("environment.create", &self.hooks.create)
        } else {
            ("environment.reset", &self.hooks.reset)
        };
        let request = self.hook(&test, command, &name);
        run_hook(handler, request, phase, &name).await?;
        let id = test.process.id;
        test.environment
            .as_mut()
            .expect("worker command environment")
            .env
            .insert("HOIMIN_ENVIRONMENT_ID".into(), name.clone().into());
        // run_owned checks the same admission gate and deadline again.
        let result = handler.run_owned(test).await?;
        if !result.output_state.is_complete()
            || handler.process_reap_failed.load(Ordering::Acquire)
            || handler.output_drain_failed.load(Ordering::Acquire)
        {
            return Err(EffectFailed::other(
                id,
                "environment.drain",
                format!("{name}: cannot confirm test process shutdown"),
            ));
        }
        if result.termination != ProcessTermination::Cancelled {
            self.leases
                .lock()
                .expect("environment pool")
                .as_mut()
                .and_then(|leases| leases.get_mut(&worker))
                .expect("registered lifecycle retains the lease")
                .reusable = true;
        }
        Ok(result)
    }

    pub(super) fn deferred(&self) -> Vec<String> {
        self.leases
            .lock()
            .expect("environment pool")
            .iter()
            .flat_map(|leases| leases.values())
            .map(|lease| {
                format!(
                    "environment.destroy: {} deferred, process drain unconfirmed",
                    lease.name
                )
            })
            .collect()
    }

    pub(super) async fn destroy(
        &self,
        handler: &ProcessHandler,
        deadline: Instant,
    ) -> Option<Vec<String>> {
        let leases = self.leases.lock().expect("environment pool").take()?;
        let mut tasks = tokio::task::JoinSet::new();
        let mut pending = BTreeMap::new();
        for (worker, lease) in leases {
            pending.insert(worker, lease.name.clone());
            let owner = handler.clone();
            let activity = ActiveCounter::enter(Arc::clone(&handler.active_lifecycles));
            tasks.spawn(async move {
                let _activity = activity;
                let request = lease.destroy.with_run_deadline(deadline);
                (
                    worker,
                    run_hook(&owner, request, "environment.destroy", &lease.name).await,
                )
            });
        }
        let mut errors = Vec::new();
        while let Ok(Some(result)) = tokio::time::timeout_at(deadline, tasks.join_next()).await {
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
        Some(errors)
    }
}

async fn run_hook(
    handler: &ProcessHandler,
    request: ProcessRequest,
    phase: &str,
    name: &str,
) -> Result<(), EffectFailed> {
    let id = request.process.id;
    let detail = match handler.run_owned(request).await {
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
