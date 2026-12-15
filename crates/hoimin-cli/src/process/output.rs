use std::{
    io::{self, SeekFrom},
    sync::{Arc, OnceLock},
};

use camino::Utf8PathBuf;
use hoimin_core::{EffectFailed, EffectId, OutputSpoolRef};
use tokio::fs::{File, OpenOptions};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeek, AsyncSeekExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;

use super::ProcessCancellation;
use crate::workspace::DiskWriteBudget;

const PIPE_CHUNK_BYTES: usize = 8 * 1024;
const PIPE_CHANNEL_CHUNKS: usize = 8;
const TRUNCATION_MARKER: &[u8] = b"\n[... hoimin output truncated ...]\n";

pub(crate) fn pipe_channel() -> (mpsc::Sender<Vec<u8>>, mpsc::Receiver<Vec<u8>>) {
    mpsc::channel(PIPE_CHANNEL_CHUNKS)
}

pub(crate) async fn drain_pipe<R>(mut reader: R, sender: mpsc::Sender<Vec<u8>>) -> io::Result<()>
where
    R: AsyncRead + Unpin,
{
    loop {
        let mut buffer = vec![0; PIPE_CHUNK_BYTES];
        let read = reader.read(&mut buffer).await?;
        if read == 0 {
            return Ok(());
        }
        buffer.truncate(read);
        if sender.send(buffer).await.is_err() {
            return Ok(());
        }
    }
}

#[derive(Clone)]
pub(super) struct SpoolFailure {
    id: EffectId,
    failure: Arc<OnceLock<EffectFailed>>,
}

impl SpoolFailure {
    pub(super) fn new(id: EffectId) -> Self {
        Self {
            id,
            failure: Arc::new(OnceLock::new()),
        }
    }

    pub(super) fn record(&self, error: &io::Error) {
        self.failure
            .get_or_init(|| super::collector_failure(self.id, error));
    }

    pub(super) fn observed(&self) -> Option<EffectFailed> {
        self.failure.get().cloned()
    }
}

pub(super) async fn collect_output(
    path: Utf8PathBuf,
    token: String,
    max_retained: u64,
    receiver: mpsc::Receiver<Vec<u8>>,
    budget: Option<(Arc<DiskWriteBudget>, ProcessCancellation)>,
    failure: Option<SpoolFailure>,
) -> io::Result<OutputSpoolRef> {
    let spool = async {
        let file = OpenOptions::new()
            .create(true)
            .truncate(true)
            .read(true)
            .write(true)
            .open(&path)
            .await?;
        let admission = if let Some((budget, cancellation)) = budget {
            let destination = file.try_clone().await?.into_std().await;
            Some(SpoolAdmission {
                budget,
                cancellation,
                failure: failure.clone(),
                path: Arc::new(path),
                destination: Arc::new(destination),
                retained: 0,
            })
        } else {
            None
        };
        Ok(FileOutputSink { file, admission })
    }
    .await;
    collect_output_with_sink(token, max_retained, receiver, spool, failure).await
}

trait OutputSink: Send {
    async fn write_ring(&mut self, capacity: u64, position: u64, chunk: &[u8]) -> io::Result<u64>;

    async fn finalize(&mut self, capacity: u64, position: u64, truncated: bool) -> io::Result<()>;
}

struct FileOutputSink {
    file: File,
    admission: Option<SpoolAdmission>,
}

struct SpoolAdmission {
    budget: Arc<DiskWriteBudget>,
    cancellation: ProcessCancellation,
    failure: Option<SpoolFailure>,
    path: Arc<Utf8PathBuf>,
    destination: Arc<std::fs::File>,
    retained: u64,
}

fn retained_growth(capacity: u64, retained: u64, chunk: u64) -> u64 {
    chunk.min(capacity.saturating_sub(retained))
}

impl SpoolAdmission {
    async fn write_ring<F: AsyncSeek + AsyncWrite + Unpin>(
        &mut self,
        file: &mut F,
        capacity: u64,
        position: u64,
        chunk: &[u8],
    ) -> io::Result<u64> {
        let additional = retained_growth(capacity, self.retained, chunk.len() as u64);
        if additional == 0 {
            return write_ring(file, capacity, position, chunk).await;
        }
        let first_write = self.retained == 0;
        let budget = Arc::clone(&self.budget);
        let path = Arc::clone(&self.path);
        let destination = Arc::clone(&self.destination);
        let decision = tokio::task::spawn_blocking(move || {
            budget.reserve(&path, additional, &destination, first_write)
        })
        .await
        .map_err(io::Error::other)
        .and_then(|result| result.map_err(io::Error::other));
        if let Err(error) = &decision {
            // Publish the failure before requesting cancellation.
            if let Some(failure) = &self.failure {
                failure.record(error);
            }
            self.cancellation.cancel();
        }
        let claim = decision?.begin_write();
        let next_position = write_ring(file, capacity, position, chunk).await?;
        file.flush().await?;
        // Dropping a claim without this acknowledgement keeps its charge pending.
        tokio::task::spawn_blocking(move || claim.complete())
            .await
            .map_err(io::Error::other)?
            .map_err(io::Error::other)?;
        self.retained += additional;
        Ok(next_position)
    }
}

impl OutputSink for FileOutputSink {
    async fn write_ring(&mut self, capacity: u64, position: u64, chunk: &[u8]) -> io::Result<u64> {
        match &mut self.admission {
            Some(admission) => {
                admission
                    .write_ring(&mut self.file, capacity, position, chunk)
                    .await
            }
            None => write_ring(&mut self.file, capacity, position, chunk).await,
        }
    }

    async fn finalize(&mut self, capacity: u64, position: u64, truncated: bool) -> io::Result<()> {
        if truncated {
            finalize_truncated(&mut self.file, capacity, position, TRUNCATION_MARKER).await
        } else {
            self.file.flush().await
        }
    }
}

async fn collect_output_with_sink<S: OutputSink>(
    token: String,
    max_retained: u64,
    mut receiver: mpsc::Receiver<Vec<u8>>,
    mut spool: io::Result<S>,
    failure: Option<SpoolFailure>,
) -> io::Result<OutputSpoolRef> {
    if let Err(error) = &spool
        && let Some(failure) = &failure
    {
        failure.record(error);
    }
    let mut count = OutputCount::new(max_retained);
    let mut ring_position = 0_u64;
    while let Some(chunk) = receiver.recv().await {
        let chunk_len = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
        count.observe(chunk_len);
        if let Ok(file) = &mut spool {
            match file.write_ring(max_retained, ring_position, &chunk).await {
                Ok(position) => ring_position = position,
                Err(error) => {
                    if let Some(failure) = &failure {
                        failure.record(&error);
                    }
                    spool = Err(error);
                }
            }
        }
    }
    // Propagate sink errors only after draining the pipes through EOF.
    let mut spool = spool?;
    count.finish(token, ring_position, &mut spool).await
}

struct OutputCount {
    capacity: u64,
    observed: u64,
    truncated: bool,
}

impl OutputCount {
    fn new(capacity: u64) -> Self {
        Self {
            capacity,
            observed: 0,
            truncated: false,
        }
    }

    fn observe(&mut self, chunk_len: u64) {
        // At u64::MAX the saturated sum cannot distinguish an exact fill
        // from a wrap. Remember the first byte beyond the remaining space.
        self.truncated |= chunk_len > self.capacity.saturating_sub(self.observed);
        self.observed = add_observed(self.observed, chunk_len);
    }

    async fn finish(
        &self,
        token: String,
        position: u64,
        spool: &mut impl OutputSink,
    ) -> io::Result<OutputSpoolRef> {
        spool
            .finalize(self.capacity, position, self.truncated)
            .await?;
        Ok(OutputSpoolRef {
            token,
            retained: self.observed.min(self.capacity),
            observed: self.observed,
        })
    }
}

async fn write_ring<F: AsyncSeek + AsyncWrite + Unpin>(
    file: &mut F,
    capacity: u64,
    position: u64,
    chunk: &[u8],
) -> io::Result<u64> {
    if capacity == 0 || chunk.is_empty() {
        return Ok(position);
    }
    let keep = retained_chunk_len(capacity, chunk.len());
    let skipped = chunk.len() - keep;
    let skipped = u64::try_from(skipped).unwrap_or(u64::MAX);
    let start = advance_ring(position, skipped, capacity);
    let first = retained_chunk_len(capacity - start, keep);

    // A successful previous write leaves the physical cursor at the logical
    // position, except at an exact ring boundary (physical capacity, logical 0).
    // Skipping an oversized prefix can also change the required start offset.
    if start != position || position == 0 {
        file.seek(SeekFrom::Start(start)).await?;
    } else {
        // Seek also completes pending writes before the next write. Preserve
        // Tokio's error normalization and ordering without issuing start_seek.
        std::future::poll_fn(|cx| std::pin::Pin::new(&mut *file).poll_complete(cx)).await?;
    }
    file.write_all(&chunk[chunk.len() - keep..chunk.len() - keep + first])
        .await?;
    if first < keep {
        file.seek(SeekFrom::Start(0)).await?;
        file.write_all(&chunk[chunk.len() - keep + first..]).await?;
    }

    let chunk_len = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
    Ok(advance_ring(position, chunk_len, capacity))
}

fn advance_ring(position: u64, amount: u64, capacity: u64) -> u64 {
    let amount = amount % capacity;
    if position >= capacity - amount {
        position - (capacity - amount)
    } else {
        position + amount
    }
}

async fn finalize_truncated(
    spool: &mut File,
    capacity: u64,
    ring_position: u64,
    marker: &[u8],
) -> io::Result<()> {
    if capacity == 0 {
        spool.set_len(0).await?;
        return spool.flush().await;
    }
    spool.flush().await?;
    if spool.metadata().await?.len() != capacity {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "output ring length changed before finalization",
        ));
    }
    reorder_truncated(spool, capacity, ring_position, marker, PIPE_CHUNK_BYTES).await
}

async fn reorder_truncated<F: AsyncRead + AsyncWrite + AsyncSeek + Unpin>(
    spool: &mut F,
    capacity: u64,
    ring_position: u64,
    marker: &[u8],
    block: usize,
) -> io::Result<()> {
    if ring_position != 0 {
        // Bring the oldest retained byte to offset zero without extending the spool.
        // A zero-width block would keep both reversal bounds unchanged.
        assert!(block > 0 && block <= usize::MAX / 2);
        let mut scratch = vec![0; 2 * block];
        reverse_range(spool, 0, ring_position, &mut scratch).await?;
        reverse_range(spool, ring_position, capacity, &mut scratch).await?;
        reverse_range(spool, 0, capacity, &mut scratch).await?;
    }
    if (marker.len() as u64) < capacity {
        spool.seek(SeekFrom::Start(0)).await?;
        spool.write_all(marker).await?;
    }
    spool.flush().await
}

async fn reverse_range<F: AsyncRead + AsyncWrite + AsyncSeek + Unpin>(
    spool: &mut F,
    mut left: u64,
    mut right: u64,
    scratch: &mut [u8],
) -> io::Result<()> {
    while right - left > 1 {
        let width = retained_chunk_len((right - left) / 2, scratch.len() / 2);
        let (front, back) = scratch[..2 * width].split_at_mut(width);
        right -= width as u64;
        spool.seek(SeekFrom::Start(left)).await?;
        spool.read_exact(front).await?;
        spool.seek(SeekFrom::Start(right)).await?;
        spool.read_exact(back).await?;
        front.reverse();
        back.reverse();
        spool.seek(SeekFrom::Start(left)).await?;
        spool.write_all(back).await?;
        spool.seek(SeekFrom::Start(right)).await?;
        spool.write_all(front).await?;
        left += width as u64;
    }
    Ok(())
}

fn retained_chunk_len(remaining: u64, chunk_len: usize) -> usize {
    usize::try_from(remaining)
        .unwrap_or(usize::MAX)
        .min(chunk_len)
}
fn add_observed(observed: u64, chunk_len: u64) -> u64 {
    observed.saturating_add(chunk_len)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::fs;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use serde::Deserialize;

    use super::{
        OutputSink, add_observed, advance_ring, collect_output, collect_output_with_sink,
        pipe_channel, retained_chunk_len,
    };

    struct FirstWriteFails {
        code: u64,
    }

    impl OutputSink for FirstWriteFails {
        fn write_ring(
            &mut self,
            _capacity: u64,
            _position: u64,
            _chunk: &[u8],
        ) -> impl Future<Output = std::io::Result<u64>> {
            std::future::ready(Err(std::io::Error::other(format!(
                "lean-error-{}",
                self.code
            ))))
        }

        fn finalize(
            &mut self,
            _capacity: u64,
            _position: u64,
            _truncated: bool,
        ) -> impl Future<Output = std::io::Result<()>> {
            std::future::poll_fn(|_| panic!("a failed sink must not be finalized"))
        }
    }

    struct ObservedFaultSink {
        write_calls: Arc<AtomicUsize>,
        finalize_calls: Arc<AtomicUsize>,
        fail_write_at: Option<usize>,
        dropped: Option<tokio::sync::oneshot::Sender<()>>,
    }

    impl OutputSink for ObservedFaultSink {
        fn write_ring(
            &mut self,
            _capacity: u64,
            _position: u64,
            _chunk: &[u8],
        ) -> impl Future<Output = std::io::Result<u64>> {
            let call = self.write_calls.fetch_add(1, Ordering::SeqCst) + 1;
            std::future::ready(if self.fail_write_at == Some(call) {
                Err(std::io::Error::other("first-write-error"))
            } else {
                Ok(0)
            })
        }

        fn finalize(
            &mut self,
            _capacity: u64,
            _position: u64,
            _truncated: bool,
        ) -> impl Future<Output = std::io::Result<()>> {
            self.finalize_calls.fetch_add(1, Ordering::SeqCst);
            std::future::ready(Err(std::io::Error::other("finalize-error")))
        }
    }

    impl Drop for ObservedFaultSink {
        fn drop(&mut self) {
            if let Some(sender) = self.dropped.take() {
                let _ = sender.send(());
            }
        }
    }

    const OUTPUT_RETENTION_CORPUS: &str =
        include_str!("../../../../formal/HoiminOracle/corpus/output-retention.jsonl");

    #[derive(Clone, Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct AuditCase {
        schema: u64,
        id: String,
        mode: String,
        scenario: String,
        capacity: u64,
        chunks: Vec<Vec<u8>>,
        observed_seed: u64,
        arithmetic_increment: u64,
        error_code: Option<u64>,
        expected_observed: u64,
        expected_retained: u64,
        expected_position: u64,
        expected_drained_chunks: u64,
        expected_bytes: Vec<u8>,
        expected_error_code: Option<u64>,
    }

    fn expected_contract() -> BTreeMap<&'static str, (&'static str, &'static str)> {
        [
            ("empty_zero", ("strict", "success")),
            ("empty_capacity", ("strict", "success")),
            ("fits_partitioned", ("strict", "success")),
            ("exact_capacity", ("strict", "success")),
            ("one_over_tiny", ("strict", "success")),
            ("marker_exact_boundary", ("strict", "success")),
            ("marker_plus_one", ("strict", "success")),
            ("recorded_receive_order", ("internal-fixture", "success")),
            ("large_chunk", ("internal-fixture", "success")),
            ("multiple_wraps", ("internal-fixture", "success")),
            ("partition_single", ("internal-fixture", "success")),
            ("partition_many", ("internal-fixture", "success")),
            (
                "create_failure_drains",
                ("internal-fixture", "create_error"),
            ),
            (
                "first_write_failure_drains",
                ("internal-fixture", "write_error"),
            ),
            ("observed_u64_saturation", ("model-only", "arithmetic")),
            ("fixture_timeout", ("infrastructure-error", "harness")),
        ]
        .into_iter()
        .collect()
    }

    fn validate_audit_case(case: &AuditCase) {
        let chunk_bytes = case.chunks.iter().fold(0_u64, |total, chunk| {
            total.saturating_add(u64::try_from(chunk.len()).unwrap())
        });
        assert_eq!(case.schema, 1, "{}", case.id);
        assert_eq!(
            case.expected_retained,
            case.expected_observed.min(case.capacity),
            "{}",
            case.id
        );
        assert!(
            case.capacity == 0 || case.expected_position < case.capacity,
            "{}",
            case.id
        );
        match (case.mode.as_str(), case.scenario.as_str()) {
            ("strict" | "internal-fixture", "success") => {
                assert_eq!(case.observed_seed, 0, "{}", case.id);
                assert_eq!(case.arithmetic_increment, 0, "{}", case.id);
                assert_eq!(case.error_code, None, "{}", case.id);
                assert_eq!(case.expected_error_code, None, "{}", case.id);
                assert_eq!(case.expected_observed, chunk_bytes, "{}", case.id);
                assert_eq!(
                    u64::try_from(case.expected_bytes.len()).unwrap(),
                    case.expected_retained,
                    "{}",
                    case.id
                );
                assert_eq!(
                    u64::try_from(case.chunks.len()).unwrap(),
                    case.expected_drained_chunks,
                    "{}",
                    case.id
                );
            }
            ("internal-fixture", "create_error" | "write_error") => {
                assert!(!case.chunks.is_empty(), "{}", case.id);
                assert_eq!(case.observed_seed, 0, "{}", case.id);
                assert_eq!(case.arithmetic_increment, 0, "{}", case.id);
                assert!(case.error_code.is_some(), "{}", case.id);
                assert_eq!(case.error_code, case.expected_error_code, "{}", case.id);
                assert_eq!(case.expected_observed, chunk_bytes, "{}", case.id);
                assert_eq!(case.expected_position, 0, "{}", case.id);
                assert!(case.expected_bytes.is_empty(), "{}", case.id);
                assert_eq!(
                    u64::try_from(case.chunks.len()).unwrap(),
                    case.expected_drained_chunks,
                    "{}",
                    case.id
                );
            }
            ("model-only", "arithmetic") => {
                assert_eq!(case.capacity, 0, "{}", case.id);
                assert!(case.chunks.is_empty(), "{}", case.id);
                assert_eq!(case.error_code, None, "{}", case.id);
                assert_eq!(case.observed_seed, u64::MAX - 2, "{}", case.id);
                assert_eq!(case.arithmetic_increment, 8, "{}", case.id);
                assert_eq!(case.expected_observed, u64::MAX, "{}", case.id);
                assert_eq!(case.expected_retained, 0, "{}", case.id);
                assert_eq!(case.expected_position, 0, "{}", case.id);
                assert_eq!(case.expected_drained_chunks, 0, "{}", case.id);
                assert!(case.expected_bytes.is_empty(), "{}", case.id);
                assert_eq!(case.expected_error_code, None, "{}", case.id);
            }
            ("infrastructure-error", "harness") => {
                assert_eq!(case.capacity, 0, "{}", case.id);
                assert!(case.chunks.is_empty(), "{}", case.id);
                assert_eq!(case.observed_seed, 0, "{}", case.id);
                assert_eq!(case.arithmetic_increment, 0, "{}", case.id);
                assert_eq!(case.error_code, None, "{}", case.id);
                assert_eq!(case.expected_observed, 0, "{}", case.id);
                assert_eq!(case.expected_retained, 0, "{}", case.id);
                assert_eq!(case.expected_position, 0, "{}", case.id);
                assert_eq!(case.expected_drained_chunks, 0, "{}", case.id);
                assert!(case.expected_bytes.is_empty(), "{}", case.id);
                assert_eq!(case.expected_error_code, None, "{}", case.id);
            }
            _ => panic!("crossed mode/scenario in {}", case.id),
        }
    }

    fn parse_audit_corpus(input: &str) -> Vec<AuditCase> {
        let cases = input
            .lines()
            .enumerate()
            .map(|(index, line)| {
                serde_json::from_str::<AuditCase>(line)
                    .unwrap_or_else(|error| panic!("line {}: {error}", index + 1))
            })
            .collect::<Vec<_>>();
        let contract = cases
            .iter()
            .map(|case| {
                (
                    case.id.as_str(),
                    (case.mode.as_str(), case.scenario.as_str()),
                )
            })
            .collect::<BTreeMap<_, _>>();
        assert_eq!(contract, expected_contract());
        assert_eq!(contract.len(), cases.len());
        cases.iter().for_each(validate_audit_case);
        cases
    }

    #[test]
    fn lean_output_retention_corpus_is_closed_and_typed() {
        assert_eq!(parse_audit_corpus(OUTPUT_RETENTION_CORPUS).len(), 16);
    }

    #[test]
    fn lean_output_retention_corpus_rejects_contract_drift() {
        let rows = OUTPUT_RETENTION_CORPUS
            .lines()
            .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
            .collect::<Vec<_>>();

        let mut unknown = rows.clone();
        unknown[0]["unexpected"] = serde_json::json!(true);

        assert!(std::panic::catch_unwind(|| parse_audit_corpus(&render_rows(unknown))).is_err());

        let mut crossed = rows.clone();
        crossed[0]["mode"] = serde_json::json!("model-only");
        assert!(std::panic::catch_unwind(|| parse_audit_corpus(&render_rows(crossed))).is_err());

        let mut duplicate = rows.clone();
        duplicate[0]["id"] = duplicate[1]["id"].clone();
        assert!(std::panic::catch_unwind(|| parse_audit_corpus(&render_rows(duplicate))).is_err());

        let mut unrelated = rows;
        unrelated[0]["error_code"] = serde_json::json!(7);
        assert!(std::panic::catch_unwind(|| parse_audit_corpus(&render_rows(unrelated))).is_err());

        let mut ignored_error_premise = OUTPUT_RETENTION_CORPUS
            .lines()
            .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
            .collect::<Vec<_>>();
        ignored_error_premise[12]["observed_seed"] = serde_json::json!(1);
        assert!(
            std::panic::catch_unwind(|| {
                parse_audit_corpus(&render_rows(ignored_error_premise))
            })
            .is_err()
        );

        let mut ignored_harness_output = OUTPUT_RETENTION_CORPUS
            .lines()
            .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
            .collect::<Vec<_>>();
        ignored_harness_output[15]["expected_position"] = serde_json::json!(1);
        assert!(
            std::panic::catch_unwind(|| {
                parse_audit_corpus(&render_rows(ignored_harness_output))
            })
            .is_err()
        );
    }

    fn render_rows(rows: Vec<serde_json::Value>) -> String {
        rows.into_iter()
            .map(|row| row.to_string())
            .collect::<Vec<_>>()
            .join("\n")
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_partialWrapStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_fullRingStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_oversizedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_ownedBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_reserveBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_spool_write_budget_measurementFailedStep_0.itf.json"))]
    #[tokio::test]
    async fn quint_spool_write_budget_charges_only_growth(#[case] trace: &str) {
        use crate::quint_itf::{number, states};
        use crate::workspace::{
            DiskMeter, DiskWriteBudget, DiskWriteReservation, FilesystemKey, RootCapability,
            SystemAvailableSpace, WorkspaceError,
        };

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let sample = &expected["sample"];
        let read = |field: &str| number(&sample[field]);
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8Path::from_path(directory.path()).unwrap();
        let retained = read("retained");
        let capacity = read("capacity");
        let chunk = read("chunk");
        fs::write(
            path.join("occupied"),
            vec![0; usize::try_from(read("owned") - retained).unwrap()],
        )
        .unwrap();
        let mut spool = super::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(path.join("output.bin"))
            .await
            .unwrap();
        spool.set_len(retained).await.unwrap();
        let meter = DiskMeter::new(
            vec![RootCapability::open(path).unwrap()],
            SystemAvailableSpace,
        );
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: read("limit").try_into().unwrap(),
                min_free_bytes: read("reserve").try_into().unwrap(),
            },
            Some(read("owned")),
            meter,
        ));
        let additional = super::retained_growth(capacity, retained, chunk);

        let decision = if additional == 0 {
            Ok(None)
        } else {
            budget
                .reserve_with(path, additional, FilesystemKey(0), false, || {
                    if sample["measured"] == true {
                        Ok(read("available"))
                    } else {
                        Err(std::io::Error::other("injected spool measurement failure"))
                    }
                })
                .map(Some)
        };
        let phase = match decision {
            Ok(claim) => {
                use tokio::io::{AsyncSeekExt, AsyncWriteExt};
                let claim = claim.map(DiskWriteReservation::begin_write);
                let position = retained % capacity;
                spool
                    .seek(std::io::SeekFrom::Start(position))
                    .await
                    .unwrap();
                super::write_ring(
                    &mut spool,
                    capacity,
                    position,
                    &vec![1; usize::try_from(chunk).unwrap()],
                )
                .await
                .unwrap();
                spool.flush().await.unwrap();
                if let Some(claim) = claim {
                    claim.complete().unwrap();
                }
                "Written"
            }
            Err(WorkspaceError::OwnedWorkspaceLimit { planned, limit }) => {
                assert_eq!(planned, limit);
                "OwnedLimit"
            }
            Err(WorkspaceError::CopyFilesystemReserve {
                available,
                reserve,
                additional,
            }) => {
                assert_eq!(available, reserve + additional);
                "ReserveLimit"
            }
            Err(WorkspaceError::Io {
                operation: "measure write capacity",
                ..
            }) => "MeasureFailed",
            Err(error) => panic!("unexpected disk decision: {error}"),
        };
        assert_eq!(phase, expected["phase"]["tag"]);
        assert_eq!(
            spool.metadata().await.unwrap().len(),
            number(&expected["retained"])
        );
    }

    #[tokio::test]
    async fn lean_success_rows_match_collect_output() {
        for case in parse_audit_corpus(OUTPUT_RETENTION_CORPUS)
            .into_iter()
            .filter(|case| case.scenario == "success")
        {
            let directory = tempfile::tempdir().unwrap();
            let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output")).unwrap();
            let (sender, receiver) = pipe_channel();
            for chunk in &case.chunks {
                sender.send(chunk.clone()).await.unwrap();
            }
            drop(sender);

            let output = collect_output(
                path.clone(),
                case.id.clone(),
                case.capacity,
                receiver,
                None,
                None,
            )
            .await
            .unwrap();
            assert_eq!(output.observed, case.expected_observed, "{}", case.id);
            assert_eq!(output.retained, case.expected_retained, "{}", case.id);
            assert_eq!(fs::read(&path).unwrap(), case.expected_bytes, "{}", case.id);
            assert!(
                !path.with_extension("finalizing").exists(),
                "{} left its managed staging file behind",
                case.id
            );
            assert_eq!(
                case.chunks.iter().fold(0, |position, chunk| {
                    advance_ring(position, u64::try_from(chunk.len()).unwrap(), case.capacity)
                }),
                case.expected_position,
                "{}",
                case.id
            );
            assert_eq!(
                u64::try_from(case.chunks.len()).unwrap(),
                case.expected_drained_chunks,
                "{}",
                case.id
            );
        }
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/output_ring_finalization_wrappedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/output_ring_finalization_alignedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/output_ring_finalization_markerBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/output_ring_finalization_emptyStep_0.itf.json"))]
    #[tokio::test]
    async fn quint_truncated_output_matches_the_rotated_ring(#[case] trace: &str) {
        use crate::quint_itf::{number, states};

        let states = states(trace);
        let ready = &states[1]["s"];
        let expected = &states.last().unwrap()["s"];
        assert_eq!(ready["phase"]["tag"], "Ready");
        assert_eq!(expected["phase"]["tag"], "Finished");
        let bytes = |value: &serde_json::Value| {
            value
                .as_array()
                .unwrap()
                .iter()
                .map(|number_value| u8::try_from(number(number_value)).unwrap())
                .collect::<Vec<_>>()
        };
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("output.bin");
        fs::write(&path, bytes(&ready["file"])).unwrap();
        let mut spool = tokio::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&path)
            .await
            .unwrap();

        super::finalize_truncated(
            &mut spool,
            number(&ready["input"]["capacity"]),
            number(&ready["position"]),
            &bytes(&ready["input"]["marker"]),
        )
        .await
        .unwrap();

        assert_eq!(fs::read(path).unwrap(), bytes(&expected["file"]));
        assert_eq!(fs::read_dir(directory.path()).unwrap().count(), 1);
    }

    #[test]
    fn lean_saturation_row_matches_owned_arithmetic_seam() {
        let case = parse_audit_corpus(OUTPUT_RETENTION_CORPUS)
            .into_iter()
            .find(|case| case.scenario == "arithmetic")
            .unwrap();

        assert_eq!(
            add_observed(case.observed_seed, case.arithmetic_increment),
            case.expected_observed
        );
    }

    #[tokio::test]
    async fn collector_drains_to_eof_and_keeps_first_write_error() {
        let (sender, receiver) = pipe_channel();
        let mut collector = tokio::spawn(collect_output_with_sink(
            "token".into(),
            8,
            receiver,
            Ok(FirstWriteFails { code: 11 }),
            None,
        ));

        for value in 0_u8..32 {
            tokio::time::timeout(Duration::from_secs(1), sender.send(vec![value]))
                .await
                .expect("collector continues draining")
                .expect("collector owns the receiver");
        }
        assert!(
            !collector.is_finished(),
            "collector waits for EOF after the error"
        );
        drop(sender);

        let error = tokio::time::timeout(Duration::from_secs(1), &mut collector)
            .await
            .expect("collector reaches EOF")
            .expect("collector task")
            .expect_err("first write fails");
        assert_eq!(error.to_string(), "lean-error-11");
    }

    #[rstest::rstest]
    #[case::input_1_1(1)]
    #[case::input_2_2(2)]
    #[tokio::test]
    async fn collector_drops_the_failed_sink_before_eof(#[case] fail_write_at: usize) {
        // Arrange: fail immediately or after a successful write.
        let write_calls = Arc::new(AtomicUsize::new(0));
        let finalize_calls = Arc::new(AtomicUsize::new(0));
        let (drop_sender, drop_receiver) = tokio::sync::oneshot::channel();
        let sink = ObservedFaultSink {
            write_calls: write_calls.clone(),
            finalize_calls: finalize_calls.clone(),
            fail_write_at: Some(fail_write_at),
            dropped: Some(drop_sender),
        };
        let (sender, receiver) = pipe_channel();
        let collector = tokio::spawn(collect_output_with_sink(
            "token".into(),
            8,
            receiver,
            Ok(sink),
            None,
        ));

        // Act: keep the channel open while the failing write is consumed.
        for _ in 0..fail_write_at {
            sender.send(vec![1]).await.unwrap();
        }
        let dropped = tokio::time::timeout(Duration::from_secs(1), drop_receiver).await;

        let waiting_for_eof = !collector.is_finished();
        for _ in 0..32 {
            tokio::time::timeout(Duration::from_secs(1), sender.send(vec![2]))
                .await
                .expect("collector continues draining")
                .unwrap();
        }
        drop(sender);

        let error = tokio::time::timeout(Duration::from_secs(1), collector)
            .await
            .expect("collector reaches EOF")
            .unwrap()
            .unwrap_err();
        // Assert: disposal precedes EOF, and draining never touches the sink again.
        dropped.expect("failed sink drops before EOF").unwrap();

        assert!(waiting_for_eof, "collector still waits for EOF");
        assert_eq!(write_calls.load(Ordering::SeqCst), fail_write_at);
        assert_eq!(finalize_calls.load(Ordering::SeqCst), 0);
        assert_eq!(error.to_string(), "first-write-error");
    }

    #[tokio::test]
    async fn collector_returns_the_finalize_error_after_successful_writes() {
        // Arrange: writes succeed, but finalization fails.
        let write_calls = Arc::new(AtomicUsize::new(0));
        let finalize_calls = Arc::new(AtomicUsize::new(0));
        let sink = ObservedFaultSink {
            write_calls: write_calls.clone(),
            finalize_calls: finalize_calls.clone(),
            fail_write_at: None,
            dropped: None,
        };
        let (sender, receiver) = pipe_channel();
        sender.send(vec![1]).await.unwrap();
        sender.send(vec![2]).await.unwrap();
        drop(sender);

        // Act.
        let error = collect_output_with_sink("token".into(), 8, receiver, Ok(sink), None)
            .await
            .unwrap_err();

        // Assert.
        assert_eq!(write_calls.load(Ordering::SeqCst), 2);
        assert_eq!(finalize_calls.load(Ordering::SeqCst), 1);
        assert_eq!(error.to_string(), "finalize-error");
    }

    #[tokio::test]
    async fn lean_fault_rows_keep_the_first_error_and_reach_eof() {
        for case in parse_audit_corpus(OUTPUT_RETENTION_CORPUS)
            .into_iter()
            .filter(|case| matches!(case.scenario.as_str(), "create_error" | "write_error"))
        {
            let code = case.expected_error_code.unwrap();
            let (sender, receiver) = pipe_channel();
            let sink = [
                Err(std::io::Error::other(format!("lean-error-{code}"))),
                Ok(FirstWriteFails { code }),
            ]
            .into_iter()
            .nth(usize::from(case.scenario == "write_error"))
            .unwrap();
            let collector = tokio::spawn(collect_output_with_sink(
                case.id.clone(),
                case.capacity,
                receiver,
                sink,
                None,
            ));
            for chunk in &case.chunks {
                sender.send(chunk.clone()).await.unwrap();
            }
            drop(sender);
            let error = collector.await.unwrap().unwrap_err();
            assert_eq!(
                error.to_string(),
                format!("lean-error-{code}"),
                "{}",
                case.id
            );
        }
    }

    #[tokio::test]
    async fn output_join_keeps_known_create_failure_when_eof_stalls() {
        use std::time::Duration;

        let directory = tempfile::tempdir().unwrap();
        let invalid_path = camino::Utf8PathBuf::from_path_buf(directory.path().to_owned()).unwrap();
        let id = hoimin_core::EffectId(11);
        let failure = super::SpoolFailure::new(id);
        let (sender, receiver) = pipe_channel();
        let collector = tokio::spawn(collect_output(
            invalid_path,
            "token".into(),
            64,
            receiver,
            None,
            Some(failure.clone()),
        ));
        // Sending past the channel capacity waits for the failed collector to start draining.
        for _ in 0..=super::PIPE_CHANNEL_CHUNKS {
            tokio::time::timeout(Duration::from_secs(2), sender.send(vec![1]))
                .await
                .unwrap()
                .unwrap();
        }
        let outcome = super::super::await_output(
            id,
            tokio::spawn(async { Ok(()) }),
            tokio::spawn(async { Ok(()) }),
            collector,
            tokio::time::Instant::now() + Duration::from_millis(25),
            Some(&failure),
        )
        .await;
        drop(sender);

        assert!(!outcome.quiescent);
        let error = outcome.result.unwrap_err();
        assert_eq!(error.failure.code(), "process.output.write");
        assert!(
            error
                .failure
                .message()
                .contains("timed out draining process output")
        );
    }

    #[tokio::test]
    async fn output_join_preserves_disk_refusal_before_eof() {
        use crate::workspace::{DiskMeter, DiskWriteBudget, RootCapability, SystemAvailableSpace};
        use std::sync::Arc;
        use std::time::Duration;

        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8Path::from_path(directory.path()).unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: 1_u64.try_into().unwrap(),
                min_free_bytes: 1_u64.try_into().unwrap(),
            },
            Some(0),
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        ));
        let cancellation = super::ProcessCancellation::new();
        let id = hoimin_core::EffectId(9);
        let failure = super::SpoolFailure::new(id);
        let (sender, receiver) = pipe_channel();
        let collector = tokio::spawn(collect_output(
            path.join("output"),
            "token".into(),
            8,
            receiver,
            Some((budget, cancellation.clone())),
            Some(failure.clone()),
        ));
        sender.send(vec![1, 2]).await.unwrap();
        tokio::time::timeout(Duration::from_secs(3), cancellation.cancelled())
            .await
            .expect("the write exceeds the owned-byte limit");
        assert!(!collector.is_finished(), "the sender still owns EOF");

        let stdout = tokio::spawn(async { Err(std::io::Error::other("fixture stdout failure")) });
        let stderr = tokio::spawn(async { Ok(()) });
        let outcome = super::super::await_output(
            id,
            stdout,
            stderr,
            collector,
            tokio::time::Instant::now() + Duration::from_millis(35),
            Some(&failure),
        )
        .await;
        drop(sender);

        assert!(
            !outcome.quiescent,
            "the collector was aborted at the deadline"
        );
        let error = outcome.result.unwrap_err();
        assert_eq!(error.failure.code(), hoimin_core::WORKSPACE_SIZE_EXCEEDED);
        assert!(error.failure.message().contains("fixture stdout failure"));
    }

    #[tokio::test]
    async fn collector_drains_to_eof_after_spool_create_failure() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let invalid_spool_path = camino::Utf8PathBuf::from_path_buf(directory.path().to_owned())
            .expect("UTF-8 temporary path");
        let (sender, receiver) = pipe_channel();
        let mut collector = tokio::spawn(collect_output(
            invalid_spool_path,
            "token".into(),
            64,
            receiver,
            None,
            None,
        ));

        tokio::task::yield_now().await;
        assert!(
            !collector.is_finished(),
            "collector must wait for EOF after a spool error"
        );
        for _ in 0..32 {
            sender.send(vec![0; 16]).await.expect("collector drains");
        }
        drop(sender);

        let error = tokio::time::timeout(Duration::from_secs(1), &mut collector)
            .await
            .expect("collector reaches EOF")
            .expect("collector task")
            .expect_err("spool creation fails");
        assert_ne!(error.kind(), std::io::ErrorKind::WriteZero);
    }

    #[tokio::test]
    async fn collector_preserves_exact_output_when_it_fits() {
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output")).unwrap();
        let (sender, receiver) = pipe_channel();
        sender.send(b"first".to_vec()).await.unwrap();
        sender.send(b"-last".to_vec()).await.unwrap();
        drop(sender);

        let output = collect_output(path.clone(), "token".into(), 64, receiver, None, None)
            .await
            .unwrap();

        assert_eq!(fs::read(path).unwrap(), b"first-last");
        assert_eq!(output.retained, 10);
        assert_eq!(output.observed, 10);
    }

    #[tokio::test]
    async fn collector_marks_truncation_and_retains_the_tail() {
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output")).unwrap();
        let (sender, receiver) = pipe_channel();
        sender.send(b"HEAD-".to_vec()).await.unwrap();
        sender.send(vec![b'x'; 100]).await.unwrap();
        sender.send(b"-TAIL".to_vec()).await.unwrap();
        drop(sender);

        let output = collect_output(path.clone(), "token".into(), 64, receiver, None, None)
            .await
            .unwrap();
        let retained = fs::read(path).unwrap();

        assert_eq!(retained.len(), 64);
        assert!(retained.starts_with(b"\n[... hoimin output truncated ...]\n"));
        assert!(retained.ends_with(b"-TAIL"));
        assert!(!retained.starts_with(b"HEAD-"));
        assert_eq!(output.retained, 64);
        assert_eq!(output.observed, 110);
    }

    #[tokio::test]
    async fn truncated_output_fits_in_its_spool_file() {
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output.bin")).unwrap();
        let occupied = path.with_extension("finalizing");
        fs::write(&occupied, b"existing file").unwrap();
        let capacity = 2 * super::PIPE_CHUNK_BYTES + 17;
        let bytes: Vec<_> = (0_u8..=250)
            .cycle()
            .take(capacity + super::PIPE_CHUNK_BYTES + 3)
            .collect();
        let (sender, receiver) = pipe_channel();
        for chunk in bytes.chunks(super::PIPE_CHUNK_BYTES) {
            sender.send(chunk.to_vec()).await.unwrap();
        }
        drop(sender);

        let output = collect_output(
            path.clone(),
            "token".into(),
            capacity as u64,
            receiver,
            None,
            None,
        )
        .await
        .unwrap();

        let marker = super::TRUNCATION_MARKER;
        let retained = fs::read(&path).unwrap();
        assert_eq!(retained.len(), capacity);
        assert_eq!(&retained[..marker.len()], marker);
        assert_eq!(
            &retained[marker.len()..],
            &bytes[bytes.len() - capacity + marker.len()..]
        );
        assert_eq!(output.retained, capacity as u64);
        assert_eq!(output.observed, bytes.len() as u64);
        assert_eq!(fs::read(occupied).unwrap(), b"existing file");
        assert_eq!(fs::read_dir(directory.path()).unwrap().count(), 2);
    }

    #[tokio::test]
    async fn collector_with_a_tiny_cap_retains_only_the_final_bytes() {
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output")).unwrap();
        let (sender, receiver) = pipe_channel();
        sender.send(b"head-tail".to_vec()).await.unwrap();
        drop(sender);

        let output = collect_output(path.clone(), "token".into(), 4, receiver, None, None)
            .await
            .unwrap();

        assert_eq!(fs::read(path).unwrap(), b"tail");
        assert_eq!(output.retained, 4);
        assert_eq!(output.observed, 9);
    }

    #[tokio::test]
    async fn collector_with_a_zero_cap_drains_without_retaining_output() {
        let directory = tempfile::tempdir().unwrap();
        let path = camino::Utf8PathBuf::from_path_buf(directory.path().join("output")).unwrap();
        let (sender, receiver) = pipe_channel();
        sender.send(b"discarded".to_vec()).await.unwrap();
        drop(sender);

        let output = collect_output(path.clone(), "token".into(), 0, receiver, None, None)
            .await
            .unwrap();

        assert_eq!(fs::read(path).unwrap(), b"");
        assert_eq!(output.retained, 0);
        assert_eq!(output.observed, 9);
    }

    #[test]
    fn observed_byte_count_saturates() {
        assert_eq!(add_observed(u64::MAX - 2, 8), u64::MAX);
    }

    #[test]
    fn retained_chunk_length_handles_a_remaining_limit_larger_than_usize() {
        assert_eq!(retained_chunk_len(u64::MAX, 16), 16);
    }
}

#[cfg(test)]
#[path = "spool_counter.rs"]
mod spool_counter;

#[cfg(test)]
#[path = "spool_reversal.rs"]
mod spool_reversal;

#[cfg(test)]
#[path = "spool_partial.rs"]
mod spool_partial;

#[cfg(test)]
#[path = "spool_oracle.rs"]
mod spool_oracle;

#[cfg(test)]
#[path = "output_io_tests.rs"]
mod io_tests;
