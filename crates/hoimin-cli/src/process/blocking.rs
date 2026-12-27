use std::sync::{Arc, atomic::AtomicUsize};

use hoimin_core::{EffectFailed, EffectId};
use tokio::time::Instant;

use super::ActiveCounter;

#[cfg(test)]
#[derive(Debug)]
pub(super) struct DropPause {
    pub(super) entered: tokio::sync::Notify,
    pub(super) release: std::sync::Mutex<std::sync::mpsc::Receiver<()>>,
    pub(super) finished: tokio::sync::Notify,
}

struct OwnedResource<T> {
    value: T,
    // Field drop order keeps activity registered throughout resource destruction.
    _activity: ActiveCounter<Arc<AtomicUsize>>,
}

pub(super) struct BlockingOwner<T: Send + 'static> {
    resource: Option<OwnedResource<T>>,
    #[cfg(test)]
    pub(super) drop_pause: Option<Arc<DropPause>>,
}

impl<T: Send + 'static> BlockingOwner<T> {
    pub(super) fn new(value: T, active: Arc<AtomicUsize>) -> Self {
        Self {
            resource: Some(OwnedResource {
                value,
                _activity: ActiveCounter::enter(active),
            }),
            #[cfg(test)]
            drop_pause: None,
        }
    }

    #[cfg(test)]
    pub(super) fn for_tests(value: T) -> Self {
        Self::new(value, Arc::default())
    }

    pub(super) fn value_mut(&mut self, id: EffectId) -> Result<&mut T, EffectFailed> {
        self.resource
            .as_mut()
            .map(|resource| &mut resource.value)
            .ok_or_else(|| missing_owner(id))
    }

    pub(super) async fn run<R: Send + 'static>(
        &mut self,
        id: EffectId,
        operation: impl FnOnce(&mut T) -> R + Send + 'static,
    ) -> Result<R, EffectFailed> {
        let (mut owner, result) = self
            .dispatch(id, operation)?
            .await
            .map_err(|error| join_failure(id, &error))?;
        self.resource = owner.resource.take();
        Ok(result)
    }

    pub(super) async fn run_before<R: Send + 'static>(
        &mut self,
        id: EffectId,
        deadline: Instant,
        operation: impl FnOnce(&mut T) -> R + Send + 'static,
    ) -> Result<Option<R>, EffectFailed> {
        if Instant::now() >= deadline {
            return Ok(None);
        }
        let task = self.dispatch(id, move |value| {
            (Instant::now() < deadline).then(|| operation(value))
        })?;
        // After expiry the dispatched task still owns and disposes of the resource.
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => return Ok(None),
            result = task => result,
        };
        if Instant::now() >= deadline {
            return Ok(None);
        }
        let (mut owner, result) = result.map_err(|error| join_failure(id, &error))?;
        self.resource = owner.resource.take();
        Ok(result)
    }

    fn dispatch<R: Send + 'static>(
        &mut self,
        id: EffectId,
        operation: impl FnOnce(&mut T) -> R + Send + 'static,
    ) -> Result<tokio::task::JoinHandle<(Self, R)>, EffectFailed> {
        let mut resource = self.resource.take().ok_or_else(|| missing_owner(id))?;
        Ok(tokio::task::spawn_blocking(move || {
            let result = operation(&mut resource.value);
            (
                Self {
                    resource: Some(resource),
                    #[cfg(test)]
                    drop_pause: None,
                },
                result,
            )
        }))
    }

    pub(super) async fn finish(&mut self, id: EffectId) -> Result<(), EffectFailed> {
        let Some(resource) = self.resource.take() else {
            return Ok(());
        };
        tokio::task::spawn_blocking(move || drop(resource))
            .await
            .map_err(|error| join_failure(id, &error))
    }
}

impl<T: Send + 'static> Drop for BlockingOwner<T> {
    fn drop(&mut self) {
        if let Some(resource) = self.resource.take() {
            #[cfg(test)]
            let pause = self.drop_pause.take();
            tokio::task::spawn_blocking(move || {
                #[cfg(test)]
                if let Some(pause) = &pause {
                    pause.entered.notify_one();
                    // Dropping the sender also unblocks cleanup on test failure.
                    let _ = pause.release.lock().unwrap().recv();
                }
                drop(resource);
                #[cfg(test)]
                if let Some(pause) = pause {
                    pause.finished.notify_one();
                }
            });
        }
    }
}

fn missing_owner(id: EffectId) -> EffectFailed {
    EffectFailed::other(
        id,
        "process.resource.owner",
        "resource owner is unavailable",
    )
}

fn join_failure(id: EffectId, error: &tokio::task::JoinError) -> EffectFailed {
    EffectFailed::other(
        id,
        "process.resource.join",
        format!("owned resource operation failed: {error}"),
    )
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, mpsc};
    use std::time::Duration;

    use hoimin_core::EffectId;
    use tokio::sync::Notify;

    use super::BlockingOwner;

    #[tokio::test(flavor = "current_thread")]
    async fn resource_wait_allows_dispatcher_progress() {
        let mut owner = BlockingOwner::for_tests(0);
        let entered = Arc::new(Notify::new());
        let operation_entered = Arc::clone(&entered);
        let (release, released) = mpsc::channel();
        let operation = owner.run(EffectId(17), move |value| {
            operation_entered.notify_one();
            let progressed = released.recv_timeout(Duration::from_secs(2)).is_ok();
            *value += 1;
            progressed
        });
        let dispatcher = async move {
            entered.notified().await;
            tokio::task::yield_now().await;
            let _ = release.send(());
        };
        let (progressed, ()) = tokio::join!(operation, dispatcher);
        assert!(progressed.unwrap(), "resource wait blocked the dispatcher");
        assert_eq!(*owner.value_mut(EffectId(17)).unwrap(), 1);
    }

    struct DropThread(tokio::sync::oneshot::Sender<std::thread::ThreadId>);

    impl Drop for DropThread {
        fn drop(&mut self) {
            let (replacement, _) = tokio::sync::oneshot::channel();
            let sender = std::mem::replace(&mut self.0, replacement);
            let _ = sender.send(std::thread::current().id());
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn cancelled_wait_keeps_owner_until_operation_returns() {
        let dispatcher_thread = std::thread::current().id();
        let (dropped, mut drop_observation) = tokio::sync::oneshot::channel();
        let mut owner = BlockingOwner::for_tests(DropThread(dropped));
        let (entered, entry) = tokio::sync::oneshot::channel();
        let (release, released) = mpsc::channel();
        let operation = owner.run(EffectId(17), move |_| {
            entered.send(()).unwrap();
            released.recv_timeout(Duration::from_secs(2)).unwrap();
        });
        let mut operation = Box::pin(operation);
        tokio::select! {
            result = &mut operation => panic!("operation finished before release: {result:?}"),
            () = async { entry.await.unwrap(); } => {}
        }
        drop(operation);
        drop(owner);
        assert!(matches!(
            drop_observation.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
        release.send(()).unwrap();
        let drop_thread = tokio::time::timeout(Duration::from_secs(2), drop_observation)
            .await
            .unwrap()
            .unwrap();
        assert_ne!(drop_thread, dispatcher_thread);
    }

    #[test]
    fn expired_queued_operation_is_skipped_by_worker() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        runtime.block_on(async {
            let (entered, started) = tokio::sync::oneshot::channel();
            let (release, released) = mpsc::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                entered.send(()).unwrap();
                released.recv_timeout(Duration::from_secs(2)).unwrap();
            });
            started.await.unwrap();
            let mut owner = BlockingOwner::for_tests(0);
            let (invoked, invocation) = tokio::sync::oneshot::channel();
            let deadline = tokio::time::Instant::now() + Duration::from_millis(100);

            let outcome = owner
                .run_before(EffectId(17), deadline, move |_| invoked.send(()))
                .await;
            release.send(()).unwrap();
            blocker.await.unwrap();

            assert!(outcome.unwrap().is_none());
            assert!(invocation.await.is_err());
        });
    }

    #[test]
    fn completed_probe_reply_is_discarded_if_observed_after_deadline() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .max_blocking_threads(1)
            .build()
            .unwrap();
        runtime.block_on(async {
            let states = crate::quint_itf::states(include_str!(
                "../../../../formal/quint/traces/process_probe_cutoff_expiredReplyStep_0.itf.json"
            ));
            let expired = &states.last().unwrap()["s"];
            let mut owner = BlockingOwner::for_tests(0);
            let budget = Duration::from_secs(1);
            let deadline = tokio::time::Instant::now() + budget;
            let (release, released) = mpsc::channel();
            let mut probe = Box::pin(owner.run_before(EffectId(17), deadline, move |_| {
                released.recv_timeout(Duration::from_secs(2)).unwrap();
                Err::<bool, _>("probe failed")
            }));
            std::future::poll_fn(|cx| {
                assert!(std::future::Future::poll(probe.as_mut(), cx).is_pending());
                std::task::Poll::Ready(())
            })
            .await;
            // The single worker completes the probe before it can run this fence.
            release.send(()).unwrap();
            tokio::task::spawn_blocking(|| ()).await.unwrap();
            assert!(tokio::time::Instant::now() < deadline);

            tokio::time::advance(budget).await;

            assert!(probe.await.unwrap().is_none());
            assert_eq!(expired["verdict"]["tag"], "Unproven");
        });
    }

    #[tokio::test(flavor = "current_thread")]
    async fn completed_unconsumed_operation_destroys_owner_off_dispatcher() {
        let (dropped, observation) = tokio::sync::oneshot::channel();
        let mut owner = BlockingOwner::for_tests(DropThread(dropped));
        let task = owner.dispatch(EffectId(17), |_| ()).unwrap();
        while !task.is_finished() {
            tokio::task::yield_now().await;
        }
        drop(task);
        drop(owner);
        assert_ne!(observation.await.unwrap(), std::thread::current().id());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn dropped_idle_owner_destruction_runs_off_dispatcher() {
        let dispatcher_thread = std::thread::current().id();
        let (dropped, observation) = tokio::sync::oneshot::channel();
        let owner = BlockingOwner::for_tests(DropThread(dropped));

        drop(owner);

        assert_ne!(observation.await.unwrap(), dispatcher_thread);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn finished_idle_owner_destruction_runs_off_dispatcher() {
        let dispatcher_thread = std::thread::current().id();
        let (dropped, observation) = tokio::sync::oneshot::channel();
        let mut owner = BlockingOwner::for_tests(DropThread(dropped));

        owner.finish(EffectId(17)).await.unwrap();
        drop(owner);

        assert_ne!(observation.await.unwrap(), dispatcher_thread);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn panic_preserves_effect_identity_and_drops_only_once() {
        let (dropped, observation) = tokio::sync::oneshot::channel();
        let mut owner = BlockingOwner::for_tests(DropThread(dropped));
        let error = owner
            .run(EffectId(17), |_| panic!("resource panic"))
            .await
            .unwrap_err();
        assert_eq!(error.id, EffectId(17));
        assert_eq!(error.failure.code(), "process.resource.join");
        assert_ne!(observation.await.unwrap(), std::thread::current().id());
        let unavailable = owner.run(EffectId(18), |_| ()).await.unwrap_err();
        assert_eq!(unavailable.id, EffectId(18));
        assert_eq!(unavailable.failure.code(), "process.resource.owner");
    }
}
