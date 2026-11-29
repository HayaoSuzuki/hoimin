use std::collections::BTreeMap;
use std::future::{Future, poll_fn};
use std::io;
use std::pin::Pin;
use std::sync::mpsc;
use std::task::Poll;
use std::time::Duration;

use hoimin_core::{DiskFailure, DiskFailureReason, DiskPolicy};
use serde_json::Value;

use super::{DiskMeasurement, DiskMonitor, FilesystemKey, MeterReading};
use crate::quint_itf::{number, states};

const LIMIT: u64 = 10;
const HEALTHY_BYTES: u64 = 1;
const TEST_TIMEOUT: Duration = Duration::from_secs(5);

struct HeldMeter {
    entered: tokio::sync::mpsc::UnboundedSender<()>,
    release: mpsc::Receiver<bool>,
}

impl DiskMeasurement for HeldMeter {
    fn measure(&self) -> io::Result<MeterReading> {
        self.entered.send(()).unwrap();
        let healthy = self.release.recv_timeout(TEST_TIMEOUT).unwrap();
        Ok(MeterReading {
            owned_bytes: if healthy { HEALTHY_BYTES } else { LIMIT },
            available_by_filesystem: BTreeMap::from([(FilesystemKey(1), 100)]),
            conservative_entries: false,
            elapsed: Duration::ZERO,
        })
    }
}

async fn first_poll<F: Future>(mut future: Pin<&mut F>) -> Poll<F::Output> {
    poll_fn(|cx| Poll::Ready(future.as_mut().poll(cx))).await
}

fn reply(state: &Value, id: u64) -> &str {
    state["replies"]["#map"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| number(&entry[0]) == id)
        .unwrap()[1]["tag"]
        .as_str()
        .unwrap()
}

fn assert_reply(result: Result<u64, DiskFailure>, expected: &str) {
    let actual = match result {
        Ok(bytes) => {
            assert_eq!(bytes, HEALTHY_BYTES);
            "Healthy"
        }
        Err(failure) => match failure.reason {
            DiskFailureReason::WorkspaceSizeExceeded(observation) => {
                assert_eq!(observation.owned_bytes, LIMIT);
                "DiskStopped"
            }
            DiskFailureReason::MeasurementFailed(message)
                if message == "disk monitor sample was abandoned" =>
            {
                "Abandoned"
            }
            DiskFailureReason::MeasurementFailed(message)
                if message == "disk monitor thread is unavailable" =>
            {
                "Unavailable"
            }
            reason => panic!("unexpected disk monitor failure: {reason:?}"),
        },
    };
    assert_eq!(actual, expected);
}

#[rstest::rstest]
#[case(include_str!("../../../../../formal/quint/traces/disk_monitor_queue_cancelQueuedStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_monitor_queue_cancelActiveStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/disk_monitor_queue_requestAfterStopStep_0.itf.json"))]
#[tokio::test]
async fn quint_disk_monitor_queue_preserves_scan_ownership(#[case] trace: &str) {
    let (entered, mut starts) = tokio::sync::mpsc::unbounded_channel();
    let (release, responses) = mpsc::channel();
    let monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldMeter {
            entered,
            release: responses,
        },
        DiskPolicy {
            max_owned_bytes: LIMIT.try_into().unwrap(),
            min_free_bytes: 1.try_into().unwrap(),
        },
        Vec::new(),
        Duration::from_secs(60),
    )
    .unwrap();
    let stop = monitor.stop_receiver();
    let mut requests = BTreeMap::new();
    let mut join = None;
    let history = states(trace);

    for pair in history.windows(2) {
        let previous = &pair[0]["s"];
        let expected = &pair[1]["s"];
        if previous["tick"] == expected["tick"] {
            continue;
        }
        let command = &expected["command"];
        match command["tag"].as_str().unwrap() {
            "Request" => {
                let id = number(&command["value"]);
                let mut request = Box::pin(monitor.sample_owned_bytes_now());
                match first_poll(request.as_mut()).await {
                    Poll::Pending => {
                        assert_eq!(reply(expected, id), "Waiting");
                        assert!(requests.insert(id, request).is_none());
                    }
                    Poll::Ready(result) => assert_reply(result, reply(expected, id)),
                }
            }
            "Cancel" => drop(requests.remove(&number(&command["value"])).unwrap()),
            "Dispatch" if expected["exited"] == true => {
                assert!(join.take().expect("stop was requested").await);
                for (id, request) in std::mem::take(&mut requests) {
                    assert_reply(request.await, reply(expected, id));
                }
            }
            "Dispatch" if expected["active"]["#bigint"] != "-1" => {
                assert_eq!(
                    tokio::time::timeout(TEST_TIMEOUT, starts.recv())
                        .await
                        .unwrap(),
                    Some(())
                );
            }
            "Dispatch" => {}
            "Finish" => {
                release.send(command["value"].as_bool().unwrap()).unwrap();
                let id = number(&previous["active"]);
                if let Some(request) = requests.remove(&id) {
                    let result = tokio::time::timeout(TEST_TIMEOUT, request).await.unwrap();
                    assert_reply(result, reply(expected, id));
                }
            }
            "Stop" => {
                let mut waiting = Box::pin(monitor.stop_and_join(TEST_TIMEOUT));
                assert!(first_poll(waiting.as_mut()).await.is_pending());
                join = Some(waiting);
            }
            command => panic!("unexpected monitor command: {command}"),
        }
    }

    let expected = &history.last().unwrap()["s"];
    assert_eq!(monitor.stats().sample_count, number(&expected["samples"]));
    assert_eq!(
        stop.borrow().as_ref().map(DiskFailure::code),
        (expected["publishedStop"] == true).then_some(hoimin_core::WORKSPACE_SIZE_EXCEEDED)
    );
    assert_eq!(
        starts.try_recv(),
        Err(tokio::sync::mpsc::error::TryRecvError::Disconnected)
    );
}
