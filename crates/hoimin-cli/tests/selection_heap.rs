#![cfg_attr(coverage_nightly, feature(coverage_attribute, stmt_expr_attributes))]
//! Selection is synchronous. Count only the selecting thread and keep
//! fixture construction and expected IDs outside the measured window.
use std::num::NonZeroUsize;

use camino::Utf8PathBuf;
use hoimin_cli::cli::{self, TopSelectionPolicy};
use hoimin_cli::plan::{RankedPlanCandidate, RankingReason, RankingReasonCode};
use hoimin_core::{ByteSpan, MutationCandidate};

#[path = "../../hoimin-core/tests/support/requested_heap.rs"]
mod heap_tracking;
#[path = "../src/plan/selection.rs"]
mod selection;

#[global_allocator]
static ALLOCATOR: heap_tracking::TrackingAllocator = heap_tracking::TrackingAllocator;

fn candidates() -> Vec<RankedPlanCandidate> {
    (0..1024)
        .map(|index| RankedPlanCandidate {
            candidate: MutationCandidate {
                id: format!("{index:04}{}", "x".repeat(4092)),
                sequence: index as u64 + 1,
                path: Utf8PathBuf::from(format!("file-{}.py", index / 128)),
                span: ByteSpan {
                    start: index as u64,
                    length: 1,
                },
                original: "x".into(),
                replacement: "y".into(),
                operator: "binary_add_sub".into(),
                line: u32::try_from(index).unwrap() + 1,
                column: 0,
                symbol: None,
                file_hash: "0".repeat(64),
            },
            rank: index + 1,
            score: 70,
            ranking_reasons: vec![RankingReason {
                code: RankingReasonCode::Arithmetic,
                score: 70,
            }],
        })
        .collect()
}

#[rstest::rstest]
#[case::strict(TopSelectionPolicy::Strict, [0, 512, 1023])]
#[case::diverse(TopSelectionPolicy::Diverse, [0, 64, 1023])]
#[case::line_diverse(TopSelectionPolicy::LineDiverse, [0, 512, 1023])]
fn offset_selection_does_not_clone_or_retain_the_discarded_prefix(
    #[case] policy: TopSelectionPolicy,
    #[case] expected_indices: [usize; 3],
) {
    const MAX_PEAK: usize = 512 * 1024;
    heap_tracking::self_check();
    let candidates = candidates();
    let one = NonZeroUsize::new(1).unwrap();

    let mut first_page_calls = None;
    for (offset, expected_index) in [0, 512, 1023].into_iter().zip(expected_indices) {
        // Eight equally sized files: round robin row is offset / 8 and
        // column is offset % 8. These positions are independent of selection.
        let window = heap_tracking::begin();
        let selected = selection::select_top_candidate_ids_at(&candidates, one, policy, offset);
        let measured = heap_tracking::finish(window);
        let (peak, calls) = (measured.peak_delta, measured.calls);
        eprintln!(
            "{policy:?} offset={offset} peak={peak} calls={calls} capacity={}",
            selected.capacity()
        );

        assert_eq!(selected, [candidates[expected_index].id.clone()]);
        // Every page builds the same one score tier; discarding borrowed
        // IDs adds no allocator calls even when clones would be freed early.
        let expected_calls = *first_page_calls.get_or_insert(calls);
        assert!(peak < MAX_PEAK, "{policy:?} offset={offset}: peak={peak}");
        assert_eq!(selected.capacity(), 1);
        assert_eq!(calls, expected_calls, "{policy:?} offset={offset}");
    }
    // Sensitivity: the old owned-prefix algorithm must exceed the same
    // bound even if someone later shrinks its returned vector.
    let window = heap_tracking::begin();
    let prefix = selection::select_top_candidate_ids(
        &candidates,
        NonZeroUsize::new(candidates.len()).unwrap(),
        policy,
    );
    let mut broken = prefix.into_iter().skip(1023).collect::<Vec<_>>();
    broken.shrink_to_fit();
    let broken_heap = heap_tracking::finish(window);
    eprintln!("{policy:?} eager_prefix_peak={}", broken_heap.peak_delta);
    assert_eq!(broken.len(), 1);
    assert!(broken_heap.calls > first_page_calls.unwrap());
    assert!(
        broken_heap.peak_delta > MAX_PEAK,
        "insensitive allocator guard: {}",
        broken_heap.peak_delta
    );

    // A clone-then-skip stream frees each discarded ID immediately: low peak
    // alone misses it, while allocation counts must reject it.
    let window = heap_tracking::begin();
    let streamed = candidates
        .iter()
        .map(|candidate| candidate.id.clone())
        .skip(1023)
        .collect::<Vec<_>>();
    let streamed_heap = heap_tracking::finish(window);
    assert_eq!(streamed.len(), 1);
    assert!(streamed_heap.peak_delta < MAX_PEAK);
    assert!(streamed_heap.calls >= candidates.len());
}

#[test]
fn measurement_excludes_an_allocation_on_another_thread() {
    use std::sync::atomic::{AtomicBool, Ordering};

    // Barrier::wait can allocate on the measuring thread.
    let start = AtomicBool::new(false);
    let done = AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            while !start.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            let unrelated = std::hint::black_box(vec![0_u8; 1024 * 1024]);
            done.store(true, Ordering::Release);
            drop(unrelated);
        });
        let window = heap_tracking::begin();
        let local = std::hint::black_box(vec![0_u8; 4096]);
        start.store(true, Ordering::Release);
        while !done.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        let measured = heap_tracking::finish(window);
        assert_eq!(measured.peak_delta, local.len());
        assert_eq!(measured.calls, 1);
        assert_eq!(measured.allocated, local.len());
    });
}
