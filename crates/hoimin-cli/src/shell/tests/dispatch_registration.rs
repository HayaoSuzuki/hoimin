//! The current-thread runtime cannot poll a submitted task until this
//! driver yields. A zero-budget drain completes in the same poll.
use super::*;

fn process(dir: &tempfile::TempDir) -> Arc<ProcessHandler> {
    Arc::new(ProcessHandler::new(
        ResourceBackend::Portable(PortableBackend::for_tests()),
        Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
    ))
}

async fn check(process: &ProcessHandler, idle: bool) {
    let report = process.drain_for_shutdown(Duration::ZERO).await;
    assert_eq!(report.all_reaped, idle, "{report:?}");
    assert_eq!(report.output_drains_joined, idle, "{report:?}");
    assert_eq!(report.secondary_errors.len(), usize::from(idle));
}

#[tokio::test(flavor = "current_thread")]
async fn submitted_worker_is_visible_until_abort_is_observed() {
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let dir = tempfile::tempdir().unwrap();
        let process = process(&dir);
        let control = RunControl::new();
        let (sender, mut receiver) = mpsc::channel(1);
        let mut tasks = JoinSet::new();
        spawn_process(
            &process,
            prepared,
            sender,
            &mut tasks,
            control.begin_dispatch().unwrap(),
            false,
        );
        control.cancel();
        check(&process, false).await;
        tasks.abort_all();
        check(&process, false).await;
        assert!(tasks.join_next().await.unwrap().unwrap_err().is_cancelled());
        assert!(receiver.recv().await.is_none());
        check(&process, true).await;
    }
}

#[tokio::test(flavor = "current_thread")]
async fn abort_after_first_poll_leaves_the_owned_registration_active() {
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let dir = tempfile::tempdir().unwrap();
        let mut process = process(&dir);
        let entry = Arc::get_mut(&mut process).unwrap().pause_entry_for_tests();
        let control = RunControl::new();
        let (sender, mut receiver) = mpsc::channel(1);
        let mut tasks = JoinSet::new();
        spawn_process(
            &process,
            prepared,
            sender,
            &mut tasks,
            control.begin_dispatch().unwrap(),
            false,
        );
        tokio::time::timeout(Duration::from_secs(10), entry.entered.notified())
            .await
            .unwrap();
        tasks.abort_all();
        assert!(tasks.join_next().await.unwrap().unwrap_err().is_cancelled());
        assert!(receiver.recv().await.is_none());
        check(&process, false).await;
        entry.release.notify_one();
        let report = process.drain_for_shutdown(Duration::from_secs(10)).await;
        assert!(
            report.all_reaped && report.output_drains_joined,
            "{report:?}"
        );
        assert!(report.secondary_errors.is_empty(), "{report:?}");
    }
}

#[tokio::test]
async fn an_unpolled_public_run_still_has_no_activity() {
    let dir = tempfile::tempdir().unwrap();
    let process = process(&dir);
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let future = process.run(prepared.request);
        check(&process, true).await;
        drop(future);
        check(&process, true).await;
    }
}
