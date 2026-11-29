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

pub(super) fn record_notice<Process>(
    roots: &mut Vec<RootRegistration<Process>>,
    notice: RegistryNotice,
    check_exit: impl FnOnce(&RootRegistration<Process>) -> Result<bool, ResourceError>,
) -> Result<(), ResourceError> {
    match notice {
        RegistryNotice::Exit(pid) => {
            if let Some(index) = roots.iter().position(|root| root.pid == pid) {
                // A packet identifies a PID, so keep the owned generation until its handle signals.
                roots[index].exit_notified = true;
                if check_exit(&roots[index])? {
                    roots.remove(index);
                }
            }
        }
        RegistryNotice::EmptyConfirmed => roots.clear(),
        RegistryNotice::Ignored => {}
    }
    Ok(())
}

pub(super) fn recheck_notified_root<Process>(
    roots: &mut Vec<RootRegistration<Process>>,
    id: Uuid,
    check_exit: impl FnOnce(&RootRegistration<Process>) -> Result<bool, ResourceError>,
) -> Result<(), ResourceError> {
    if let Some(index) = roots
        .iter()
        .position(|root| root.id == id && root.exit_notified)
        && check_exit(&roots[index])?
    {
        roots.remove(index);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io;

    use uuid::Uuid;

    use crate::quint_itf::{number, states};

    use super::{
        RegistryNotice, ResourceError, RootRegistration, recheck_notified_root, record_notice,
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
                    RegistryNotice::Exit(u32::try_from(number(&value["target"])).unwrap()),
                    check,
                ),
                "Recheck" => recheck_notified_root(
                    &mut roots,
                    Uuid::from_u128(u128::from(number(&value["target"]))),
                    check,
                ),
                "Zero" => {
                    let notice = if value.as_bool().unwrap() {
                        RegistryNotice::EmptyConfirmed
                    } else {
                        RegistryNotice::Ignored
                    };
                    record_notice(&mut roots, notice, |_| panic!("unexpected handle wait"))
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
}
