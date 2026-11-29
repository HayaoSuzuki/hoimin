use std::collections::BTreeMap;
use std::sync::Arc;

use camino::Utf8Path;

use super::{
    DiskMeter, DiskWriteBudget, DiskWriteReservation, FilesystemKey, RootCapability,
    SystemAvailableSpace, WriteBytes,
};
use crate::quint_itf::{number, states};
use crate::workspace::WorkspaceError;

const LIMIT: u64 = 13;
const FLOOR: u64 = 1;

fn filesystem_bytes(value: &serde_json::Value) -> BTreeMap<FilesystemKey, u64> {
    value["#map"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| (FilesystemKey(number(&entry[0])), number(&entry[1])))
        .filter(|(_, bytes)| *bytes != 0)
        .collect()
}

fn replay_reservation(
    budget: &Arc<DiskWriteBudget>,
    path: &Utf8Path,
    previous: &serde_json::Value,
    expected: &serde_json::Value,
    pending_on: &BTreeMap<FilesystemKey, u64>,
) -> Option<DiskWriteReservation> {
    let command = &expected["command"];
    let filesystem = FilesystemKey(number(&command["destination"]));
    let bytes = WriteBytes {
        owned: number(&command["owned"]),
        filesystem: number(&command["payload"]),
    };
    let free = filesystem_bytes(&previous["freeOn"])[&filesystem];
    let result = budget.reserve_write(
        path,
        bytes,
        filesystem,
        command["refresh"].as_bool().unwrap(),
        || Ok(free),
    );
    match result {
        Ok(reservation) => {
            assert_eq!(expected["outcome"]["tag"], "Ok");
            Some(reservation)
        }
        Err(WorkspaceError::OwnedWorkspaceLimit { planned, limit }) => {
            assert_eq!(expected["outcome"]["tag"], "OwnedRefused");
            let projected =
                number(&expected["visibleOwned"]) + number(&expected["pendingOwned"]) + bytes.owned;
            assert_eq!((planned, limit), (projected, LIMIT));
            None
        }
        Err(WorkspaceError::CopyFilesystemReserve {
            available,
            reserve,
            additional,
        }) => {
            assert_eq!(expected["outcome"]["tag"], "FilesystemRefused");
            let pending = pending_on.get(&filesystem).copied().unwrap_or(0);
            assert_eq!(
                (available, reserve, additional),
                (free, FLOOR, pending + bytes.filesystem)
            );
            None
        }
        Err(error) => panic!(
            "unexpected disk budget error at {}: {error}",
            expected["tick"]
        ),
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_1.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_2.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_3.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_sharedDestinationStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_multipleCancellationsStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_write_claims_visibilityBeforeCompletionStep_0.itf.json"))]
fn quint_disk_write_claims_reconcile_only_unused_charges(#[case] trace: &str) {
    let history = states(trace);
    let initial = &history[0]["s"];
    let initial_owned = number(&initial["visibleOwned"]);
    let directory = tempfile::tempdir().unwrap();
    let path = Utf8Path::from_path(directory.path()).unwrap();
    std::fs::write(
        path.join("occupied"),
        vec![0; usize::try_from(initial_owned).unwrap()],
    )
    .unwrap();
    let budget = Arc::new(DiskWriteBudget::new(
        hoimin_core::DiskPolicy {
            max_owned_bytes: LIMIT.try_into().unwrap(),
            min_free_bytes: FLOOR.try_into().unwrap(),
        },
        Some(initial_owned),
        DiskMeter::new(
            vec![RootCapability::open(path).unwrap()],
            SystemAvailableSpace,
        ),
    ));
    let mut reservations = BTreeMap::new();
    let mut writers = BTreeMap::new();

    for pair in history.windows(2) {
        let previous = &pair[0]["s"];
        let expected = &pair[1]["s"];
        if previous["tick"] == expected["tick"] {
            continue;
        }
        let command = &expected["command"];
        let id = number(&command["id"]);
        let pending_owned = number(&expected["pendingOwned"]);
        let pending_on = filesystem_bytes(&expected["pendingOn"]);
        let visible_owned = number(&expected["visibleOwned"]);
        match command["operation"]["tag"].as_str().unwrap() {
            "Reserve" => {
                if let Some(reservation) =
                    replay_reservation(&budget, path, previous, expected, &pending_on)
                {
                    assert!(reservations.insert(id, reservation).is_none());
                }
            }
            "Begin" => {
                let claim = reservations.remove(&id).unwrap().begin_write();
                assert!(writers.insert(id, claim).is_none());
            }
            "Write" => {
                let owned = usize::try_from(writers[&id].bytes.owned).unwrap();
                std::fs::write(path.join(id.to_string()), vec![0; owned]).unwrap();
            }
            "Cancel" => drop(reservations.remove(&id).unwrap()),
            "Abandon" => drop(writers.remove(&id).unwrap()),
            "Complete" => writers.remove(&id).unwrap().complete().unwrap(),
            "Measure" => {
                let measured = budget.measure_owned_copy_space(path).unwrap();
                assert_eq!(measured.owned, visible_owned + pending_owned);
            }
            operation => panic!("unexpected disk budget operation: {operation}"),
        }
        let actual = budget.state.lock().unwrap();
        assert_eq!(actual.upper_owned, number(&expected["upperOwned"]));
        assert_eq!(actual.pending, pending_owned);
        assert_eq!(actual.pending_by_filesystem, pending_on);
    }
}
