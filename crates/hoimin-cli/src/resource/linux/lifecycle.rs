use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Mutex};

use uuid::Uuid;

use super::{
    CgroupEventCounters, ResourceError, parse_event_counters, run_cleanup_after_accounting,
    violations_since,
};

#[derive(Debug)]
pub(super) struct LinuxRunCgroup {
    pub(super) path: PathBuf,
    #[cfg(target_os = "linux")]
    pub(super) diagnostics: Vec<String>,
    pub(super) state: Mutex<RunState>,
    pub(super) close_gate: Mutex<()>,
}

#[derive(Debug, Default)]
pub(super) struct RunState {
    pub(super) closed: bool,
    pub(super) cleaned: bool,
    pub(super) roots: HashMap<Uuid, RootEntry>,
}

#[derive(Debug)]
pub(super) struct RootEntry {
    pub(super) root: Arc<RootCgroup>,
    pub(super) signal: Arc<RootSignal>,
    pub(super) active: bool,
    pub(super) counters: CgroupEventCounters,
}

impl RootEntry {
    fn refresh_events(&mut self) -> Result<(), ResourceError> {
        if self.active {
            let next = read_events(&self.root.path)?;
            let violations = violations_since(self.counters, next);
            self.counters = next;
            if violations != 0 {
                self.signal
                    .violations
                    .fetch_or(violations, Ordering::AcqRel);
            }
        }
        Ok(())
    }
}

#[derive(Debug)]
pub(super) struct RootCgroup {
    pub(super) id: Uuid,
    pub(super) path: PathBuf,
    pub(super) cleanup_gate: Mutex<()>,
}

#[derive(Debug, Default)]
pub(super) struct RootSignal {
    pub(super) violations: AtomicU8,
}

impl LinuxRunCgroup {
    pub(super) fn prepare_root_with(
        &self,
        max_processes: u32,
        validate_limit: impl FnOnce() -> Result<(), ResourceError>,
        create_root: impl FnOnce(&Path) -> Result<PathBuf, ResourceError>,
        write_memory: impl FnOnce(&Path) -> Result<(), ResourceError>,
        mut write_limit: impl FnMut(&Path, &[u8]) -> Result<(), ResourceError>,
        remove_partial: impl FnOnce(&Path) -> Result<(), ResourceError>,
    ) -> Result<(Arc<RootCgroup>, Arc<RootSignal>), ResourceError> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(ResourceError::RunClosed);
        }
        // Reject invalid limits before creating a root cgroup or launching a child.
        validate_limit()?;
        let path = create_root(&self.path)?;
        let setup = (|| {
            write_memory(&path.join("memory.max"))?;
            write_limit(&path.join("pids.max"), max_processes.to_string().as_bytes())?;
            write_limit(&path.join("memory.oom.group"), b"1")?;
            read_events(&path)
        })();
        let counters = match setup {
            Ok(counters) => counters,
            Err(operation) => {
                return Err(match remove_partial(&path) {
                    Ok(()) => operation,
                    Err(cleanup) => ResourceError::CgroupOperationAndCleanup {
                        operation: Box::new(operation),
                        cleanup: Box::new(cleanup),
                    },
                });
            }
        };
        let root = Arc::new(RootCgroup {
            id: Uuid::new_v4(),
            path,
            cleanup_gate: Mutex::new(()),
        });
        let signal = Arc::new(RootSignal::default());
        state.roots.insert(
            root.id,
            RootEntry {
                root: Arc::clone(&root),
                signal: Arc::clone(&signal),
                active: false,
                counters,
            },
        );
        Ok((root, signal))
    }

    pub(super) fn attach_root_with<Launcher>(
        &self,
        root: &RootCgroup,
        signal: &Arc<RootSignal>,
        child_id: Option<u32>,
        wait_for_stop: impl FnOnce(i32) -> Result<Launcher, ResourceError>,
        write_membership: impl FnOnce(&Path, i32, &Launcher) -> Result<(), ResourceError>,
        resume: impl FnOnce(i32, &Launcher) -> Result<(), ResourceError>,
    ) -> Result<(i32, Launcher), ResourceError> {
        let pid = i32::try_from(child_id.ok_or(ResourceError::MissingProcessId)?)
            .map_err(|_| ResourceError::InvalidCgroupData("child pid overflow".into()))?;
        let launcher = wait_for_stop(pid)?;
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.closed {
            return Err(ResourceError::RunClosed);
        }
        let entry = state.roots.get_mut(&root.id).ok_or_else(|| {
            ResourceError::InvalidCgroupData("prepared root cgroup is missing".into())
        })?;
        debug_assert!(Arc::ptr_eq(&entry.signal, signal));
        write_membership(&root.path.join("cgroup.procs"), pid, &launcher)?;
        entry.active = true;
        resume(pid, &launcher)?;
        Ok((pid, launcher))
    }

    pub(super) fn terminate_root_with(
        &self,
        root: &RootCgroup,
        live_root_pid: Option<i32>,
        cleanup: impl FnOnce(&Path, Option<i32>) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        let _cleanup_guard = root
            .cleanup_gate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let accounting = Self::refresh_root_events(&mut state, root.id).err();
        let Some(entry) = state.roots.get_mut(&root.id) else {
            return Ok(());
        };
        let was_active = entry.active;
        entry.active = false;
        drop(state);
        let mut cleaned = false;
        let result = run_cleanup_after_accounting(accounting, || {
            let result = cleanup(&root.path, live_root_pid);
            cleaned = result.is_ok();
            result
        });
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if cleaned {
            state.roots.remove(&root.id);
        } else if let Some(entry) = state.roots.get_mut(&root.id) {
            entry.active = was_active;
        }
        result
    }

    pub(super) fn refresh_root_events(state: &mut RunState, id: Uuid) -> Result<(), ResourceError> {
        if !state.cleaned
            && let Some(entry) = state.roots.get_mut(&id)
        {
            entry.refresh_events()?;
        }
        Ok(())
    }

    pub(super) fn close_with(
        &self,
        mut cleanup: impl FnMut(&Path, Option<i32>) -> Result<(), ResourceError>,
    ) -> Result<(), ResourceError> {
        let _close_guard = self
            .close_gate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.closed = true;
        if state.cleaned {
            return Ok(());
        }
        let mut roots: Vec<_> = state
            .roots
            .values()
            .map(|entry| Arc::clone(&entry.root))
            .collect();
        drop(state);
        roots.sort_by_key(|root| root.id);
        let _root_guards: Vec<_> = roots
            .iter()
            .map(|root| {
                root.cleanup_gate
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
            })
            .collect();
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut accounting = None;
        let active_roots: Vec<_> = state
            .roots
            .iter_mut()
            .filter_map(|(id, entry)| {
                if let Err(error) = entry.refresh_events() {
                    accounting.get_or_insert(error);
                }
                let was_active = entry.active;
                entry.active = false;
                was_active.then_some(*id)
            })
            .collect();
        drop(state);
        let mut first_error = None;
        for root in &roots {
            match cleanup(&root.path, None) {
                Ok(()) => {
                    self.state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .roots
                        .remove(&root.id);
                }
                Err(error) if first_error.is_none() => first_error = Some(error),
                Err(_) => {}
            }
        }
        let run_cleanup = cleanup(&self.path, None);
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if run_cleanup.is_ok() {
            state.roots.clear();
            state.cleaned = true;
        } else {
            for id in active_roots {
                if let Some(entry) = state.roots.get_mut(&id) {
                    entry.active = true;
                }
            }
        }
        let cleanup = first_error.map_or(run_cleanup, Err);
        run_cleanup_after_accounting(accounting, || cleanup)
    }
}

pub(super) fn read_events(path: &Path) -> Result<CgroupEventCounters, ResourceError> {
    let memory = fs::read(path.join("memory.events"))
        .map_err(|error| ResourceError::io("read cgroup memory events", error))?;
    let pids = fs::read(path.join("pids.events"))
        .map_err(|error| ResourceError::io("read cgroup process events", error))?;
    parse_event_counters(&memory, &pids, true)
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::sync::{Arc, Mutex};

    use uuid::Uuid;

    use super::{CgroupEventCounters, RootCgroup, RootEntry, RootSignal};
    use crate::quint_itf::number;

    #[rstest::rstest]
    #[case::zero(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_zeroStep_0.itf.json"))]
    #[case::positive(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_positiveStep_0.itf.json"))]
    #[case::memory_missing(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_memoryMissingStep_0.itf.json"))]
    #[case::processes_missing(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_processesMissingStep_0.itf.json"))]
    #[case::memory_duplicate(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_memoryDuplicateStep_0.itf.json"))]
    #[case::processes_duplicate(include_str!("../../../../../formal/quint/traces/cgroup_terminal_counters_processesDuplicateStep_0.itf.json"))]
    fn active_sample_requires_exactly_one_terminal_counter(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let before = &history[0]["s"];
        let expected = &history.last().unwrap()["s"];
        let evidence = &expected["evidence"];
        let directory = tempfile::tempdir().unwrap();
        for (file, key, field) in [
            ("memory.events", "oom_kill", "memory"),
            ("pids.events", "max", "processes"),
        ] {
            let contents = match evidence[field]["tag"].as_str().unwrap() {
                "SingleZero" => format!("{key} 0\n"),
                "SinglePositive" => format!("{key} 1\n"),
                "Missing" => "unknown 0\n".to_owned(),
                "Duplicate" => format!("{key} 0\n{key} 8\n"),
                tag => panic!("unexpected counter shape {tag}"),
            };
            fs::write(directory.path().join(file), contents).unwrap();
        }
        let mut entry = RootEntry {
            root: Arc::new(RootCgroup {
                id: Uuid::nil(),
                path: directory.path().to_owned(),
                cleanup_gate: Mutex::new(()),
            }),
            signal: Arc::new(RootSignal::default()),
            active: true,
            counters: CgroupEventCounters {
                oom_kill: number(&before["recordedMemory"]),
                pids_max: number(&before["recordedProcesses"]),
                ..CgroupEventCounters::default()
            },
        };

        let result = entry.refresh_events();
        assert_eq!(
            result.is_ok(),
            expected["outcome"]["tag"] == "Recorded",
            "{result:?}"
        );
        assert_eq!(entry.counters.oom_kill, number(&expected["recordedMemory"]));
        assert_eq!(
            entry.counters.pids_max,
            number(&expected["recordedProcesses"])
        );
    }
}
