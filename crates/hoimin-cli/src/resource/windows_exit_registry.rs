use uuid::Uuid;

use super::ResourceError;

#[derive(Debug)]
pub(super) struct RootRegistration<Process> {
    pub(super) id: Uuid,
    pub(super) pid: u32,
    pub(super) process: Option<Process>,
    exit_notified: bool,
}

impl<Process> RootRegistration<Process> {
    pub(super) fn new(id: Uuid, pid: u32, process: Option<Process>) -> Self {
        Self {
            id,
            pid,
            process,
            exit_notified: false,
        }
    }
}

#[derive(Clone, Copy)]
pub(super) enum RegistryNotice {
    Exit(u32),
    EmptyConfirmed,
    Ignored,
}

#[derive(Debug, Default)]
pub(super) struct RegistrySweep {
    next: usize,
    end: usize,
}

impl RegistrySweep {
    fn remove<Process>(&mut self, roots: &mut Vec<RootRegistration<Process>>, index: usize) {
        roots.remove(index);
        self.next -= usize::from(index < self.next);
        self.end -= usize::from(index < self.end);
    }

    pub(super) fn reap_exited<Process>(
        &mut self,
        roots: &mut Vec<RootRegistration<Process>>,
        budget: usize,
        mut check_exit: impl FnMut(&RootRegistration<Process>) -> Result<bool, ResourceError>,
    ) {
        if budget == 0 {
            return;
        }
        // Capture the end of the round so new registrations cannot postpone the next round.
        if self.next == self.end {
            self.next = 0;
            self.end = roots.len();
        }
        for _ in 0..budget.min(self.end - self.next) {
            if matches!(check_exit(&roots[self.next]), Ok(true)) {
                self.remove(roots, self.next);
            } else {
                // A failed check keeps the handle and can be retried in the next round.
                self.next += 1;
            }
        }
    }
}

pub(super) fn record_notice<Process>(
    roots: &mut Vec<RootRegistration<Process>>,
    sweep: &mut RegistrySweep,
    notice: RegistryNotice,
    check_exit: impl FnOnce(&RootRegistration<Process>) -> Result<bool, ResourceError>,
) -> Result<(), ResourceError> {
    match notice {
        RegistryNotice::Exit(pid) => {
            if let Some(index) = roots.iter().position(|root| root.pid == pid) {
                // A packet identifies a PID, so keep the owned generation until its handle signals.
                roots[index].exit_notified = true;
                if check_exit(&roots[index])? {
                    sweep.remove(roots, index);
                }
            }
        }
        RegistryNotice::EmptyConfirmed => {
            roots.clear();
            *sweep = RegistrySweep::default();
        }
        RegistryNotice::Ignored => {}
    }
    Ok(())
}

pub(super) fn recheck_notified_root<Process>(
    roots: &mut Vec<RootRegistration<Process>>,
    sweep: &mut RegistrySweep,
    id: Uuid,
    check_exit: impl FnOnce(&RootRegistration<Process>) -> Result<bool, ResourceError>,
) -> Result<(), ResourceError> {
    if let Some(index) = roots
        .iter()
        .position(|root| root.id == id && root.exit_notified)
        && check_exit(&roots[index])?
    {
        sweep.remove(roots, index);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io;

    use uuid::Uuid;

    use crate::quint_itf::{number, states};

    use super::{
        RegistryNotice, RegistrySweep, ResourceError, RootRegistration, recheck_notified_root,
        record_notice,
    };

    #[rstest::rstest]
    #[case::early_exit(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_earlyExitStep_0.itf.json"))]
    #[case::recycled_pid(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_recycledPidStep_0.itf.json"))]
    #[case::probe_failure(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_probeFailureStep_0.itf.json"))]
    #[case::oldest_first(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_oldestFirstStep_0.itf.json"))]
    #[case::empty_proof(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_emptyProofStep_0.itf.json"))]
    #[case::seed_0(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_0.itf.json"))]
    #[case::seed_1(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_1.itf.json"))]
    #[case::seed_2(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_2.itf.json"))]
    #[case::seed_3(include_str!("../../../../formal/quint/traces/windows_root_exit_registry_3.itf.json"))]
    fn windows_root_exit_registry_matches_quint(#[case] trace: &str) {
        let mut roots = Vec::new();
        let mut sweep = RegistrySweep::default();
        let mut next = 1;
        let mut step = 0;
        for pair in states(trace).windows(2) {
            let expected = &pair[1]["s"];
            if number(&expected["steps"]) == step {
                assert_eq!(expected, &pair[0]["s"]);
                continue;
            }
            step += 1;
            assert_eq!(number(&expected["steps"]), step);
            let command = &expected["last"];
            let value = &command["value"];
            let check = |root: &RootRegistration<bool>| {
                if value["checkOk"] == true {
                    Ok(root.process.unwrap())
                } else {
                    Err(ResourceError::io(
                        "wait for root process exit",
                        io::Error::from_raw_os_error(6),
                    ))
                }
            };
            let result = match command["tag"].as_str().unwrap() {
                "Register" => {
                    roots.push(RootRegistration::new(
                        Uuid::from_u128(next),
                        u32::try_from(number(value)).unwrap(),
                        Some(false),
                    ));
                    next += 1;
                    Ok(())
                }
                "Signal" => {
                    let id = Uuid::from_u128(u128::from(number(value)));
                    if let Some(root) = roots.iter_mut().find(|root| root.id == id) {
                        root.process = Some(true);
                    }
                    Ok(())
                }
                "Exit" => record_notice(
                    &mut roots,
                    &mut sweep,
                    RegistryNotice::Exit(u32::try_from(number(&value["target"])).unwrap()),
                    check,
                ),
                "Recheck" => recheck_notified_root(
                    &mut roots,
                    &mut sweep,
                    Uuid::from_u128(u128::from(number(&value["target"]))),
                    check,
                ),
                "Zero" => {
                    let notice = if value.as_bool().unwrap() {
                        RegistryNotice::EmptyConfirmed
                    } else {
                        RegistryNotice::Ignored
                    };
                    record_notice(&mut roots, &mut sweep, notice, |_| {
                        panic!("unexpected handle wait")
                    })
                }
                unknown => panic!("unknown root registry command {unknown}"),
            };
            if expected["failed"] == true {
                assert!(matches!(
                    result,
                    Err(ResourceError::Io { operation: "wait for root process exit", source })
                        if source.raw_os_error() == Some(6)
                ));
            } else {
                result.unwrap();
            }
            let entries = expected["roots"].as_array().unwrap();
            assert_eq!(roots.len(), entries.len());
            for (root, entry) in roots.iter().zip(entries) {
                assert_eq!(root.id.as_u128(), u128::from(number(&entry["id"])));
                assert_eq!(u64::from(root.pid), number(&entry["pid"]));
                assert_eq!(root.process, entry["signaled"].as_bool());
                assert_eq!(root.exit_notified, entry["notified"] == true);
            }
        }
    }

    fn sweep_probe(root: &RootRegistration<&str>) -> Result<bool, ResourceError> {
        match root.process.unwrap() {
            "Running" => Ok(false),
            "Signaled" => Ok(true),
            "Failed" => Err(ResourceError::io(
                "wait for root process exit",
                io::Error::from_raw_os_error(6),
            )),
            unknown => panic!("unknown probe reply {unknown}"),
        }
    }

    #[rstest::rstest]
    #[case::missing_notice(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_missingNoticeStep_0.itf.json"))]
    #[case::failed_probe(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_failedProbeStep_0.itf.json"))]
    #[case::append_during_round(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_appendDuringRoundStep_0.itf.json"))]
    #[case::removals(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_removalsStep_0.itf.json"))]
    #[case::seed_0(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_0.itf.json"))]
    #[case::seed_1(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_1.itf.json"))]
    #[case::seed_2(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_2.itf.json"))]
    #[case::seed_3(include_str!("../../../../formal/quint/traces/windows_root_registry_sweep_3.itf.json"))]
    fn windows_root_registry_sweep_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let mut sweep = RegistrySweep::default();
        let mut roots = Vec::new();
        let mut next_pid = 1;
        let mut step = 0;
        for pair in history.windows(2) {
            let expected = &pair[1]["s"];
            if number(&expected["steps"]) == step {
                assert_eq!(expected, &pair[0]["s"]);
                continue;
            }
            step += 1;
            assert_eq!(step, number(&expected["steps"]));
            let command = &expected["last"];
            let value = &command["value"];
            let mut checked = Vec::new();
            match command["tag"].as_str().unwrap() {
                "Register" => {
                    roots.push(RootRegistration::new(
                        Uuid::from_u128(u128::from(next_pid)),
                        next_pid,
                        Some("Running"),
                    ));
                    next_pid += 1;
                }
                "SetReply" => {
                    let id = Uuid::from_u128(u128::from(number(&value["id"])));
                    if let Some(root) = roots.iter_mut().find(|root| root.id == id) {
                        root.process = value["reply"]["tag"].as_str();
                    }
                }
                "Sweep" => sweep.reap_exited(
                    &mut roots,
                    usize::try_from(number(value)).unwrap(),
                    |root| {
                        checked.push(u64::from(root.pid));
                        sweep_probe(root)
                    },
                ),
                "RecordExit" => {
                    let pid = u32::try_from(number(value)).unwrap();
                    // This command represents a packet with confirmed handle evidence.
                    let confirmed = roots
                        .iter()
                        .any(|root| root.pid == pid && root.process == Some("Signaled"));
                    if confirmed {
                        record_notice(
                            &mut roots,
                            &mut sweep,
                            RegistryNotice::Exit(pid),
                            sweep_probe,
                        )
                        .unwrap();
                    }
                }
                "RecordEmpty" => record_notice(
                    &mut roots,
                    &mut sweep,
                    RegistryNotice::EmptyConfirmed,
                    |_| panic!("confirmed emptiness requires no handle probe"),
                )
                .unwrap(),
                unknown => panic!("unknown sweep command {unknown}"),
            }
            let visited = expected["visited"].as_array().unwrap();
            let pending = expected["pending"].as_array().unwrap();
            let appended = expected["appended"].as_array().unwrap();
            assert_eq!(sweep.next, visited.len());
            assert_eq!(sweep.end, visited.len() + pending.len());
            assert_eq!(roots.len(), visited.len() + pending.len() + appended.len());
            assert_eq!(
                checked,
                expected["checked"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|root| number(&root["id"]))
                    .collect::<Vec<_>>()
            );
            for (root, entry) in roots
                .iter()
                .zip(visited.iter().chain(pending).chain(appended))
            {
                assert_eq!(u64::from(root.pid), number(&entry["id"]));
                assert_eq!(root.process, entry["reply"]["tag"].as_str());
            }
        }
    }
}
