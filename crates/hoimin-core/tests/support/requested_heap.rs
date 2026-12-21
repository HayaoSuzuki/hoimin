//! Requested-byte changes on the measured thread, excluding libtest activity.
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::marker::PhantomData;

pub struct TrackingAllocator;

#[derive(Clone, Copy, Debug, Default)]
pub struct Measurement {
    pub retained_delta: i128,
    pub peak_delta: usize,
    /// Total requested bytes, including the full new size of each resize.
    pub allocated: usize,
    /// Successful allocation and resize calls, including shrinking resizes.
    pub calls: usize,
}

thread_local! {
    static WINDOW: Cell<Option<Measurement>> = const { Cell::new(None) };
}

fn changed(delta: i128, request: Option<usize>) {
    // A const Cell requires no allocator work and try_with tolerates TLS teardown.
    let _ = WINDOW.try_with(|slot| {
        if let Some(mut window) = slot.get() {
            if let Some(bytes) = request {
                window.calls = window.calls.saturating_add(1);
                window.allocated = window.allocated.saturating_add(bytes);
            }
            window.retained_delta += delta;
            window.peak_delta = window
                .peak_delta
                .max(usize::try_from(window.retained_delta).unwrap_or_default());
            slot.set(Some(window));
        }
    });
}

unsafe impl GlobalAlloc for TrackingAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let pointer = unsafe { System.alloc(layout) };
        if pointer.is_null() {
            // System allocator OOM cannot be injected safely; preserve its null return
            // without treating failed allocation as live or allocated test bytes.
            #[cfg(coverage_nightly)]
            {
                return (#[coverage(off)]
                || pointer)();
            }
            #[cfg(not(coverage_nightly))]
            {
                return pointer;
            }
        }
        changed(layout.size() as i128, Some(layout.size()));
        pointer
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let pointer = unsafe { System.alloc_zeroed(layout) };
        if pointer.is_null() {
            // System allocator OOM cannot be injected safely; preserve its null return
            // without treating failed allocation as live or allocated test bytes.
            #[cfg(coverage_nightly)]
            {
                return (#[coverage(off)]
                || pointer)();
            }
            #[cfg(not(coverage_nightly))]
            {
                return pointer;
            }
        }
        changed(layout.size() as i128, Some(layout.size()));
        pointer
    }

    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        changed(-(layout.size() as i128), None);
        unsafe { System.dealloc(pointer, layout) };
    }

    unsafe fn realloc(&self, pointer: *mut u8, old: Layout, new_size: usize) -> *mut u8 {
        let replacement = unsafe { System.realloc(pointer, old, new_size) };
        if replacement.is_null() {
            // System allocator OOM cannot be injected safely; preserve its null return
            // without treating failed allocation as live or allocated test bytes.
            #[cfg(coverage_nightly)]
            {
                return (#[coverage(off)]
                || replacement)();
            }
            #[cfg(not(coverage_nightly))]
            {
                return replacement;
            }
        }
        changed(new_size as i128 - old.size() as i128, Some(new_size));
        replacement
    }
}

/// A synchronous window must end on the thread that opened it.
#[must_use]
pub struct Baseline(PhantomData<*mut ()>);

impl Drop for Baseline {
    fn drop(&mut self) {
        WINDOW.set(None);
    }
}

pub fn begin() -> Baseline {
    WINDOW.with(|slot| {
        assert!(slot.get().is_none());
        slot.set(Some(Measurement::default()));
    });
    Baseline(PhantomData)
}

pub fn finish(_baseline: Baseline) -> Measurement {
    WINDOW.get().expect("measurement was started")
}

pub fn self_check() {
    let baseline = begin();
    unsafe {
        let small = Layout::from_size_align(16, 8).unwrap();
        let large = Layout::from_size_align(32, 8).unwrap();
        let tiny = Layout::from_size_align(8, 8).unwrap();
        let pointer = TrackingAllocator.alloc(small);
        assert!(!pointer.is_null());
        let pointer = TrackingAllocator.realloc(pointer, small, large.size());
        assert!(!pointer.is_null());
        let pointer = TrackingAllocator.realloc(pointer, large, tiny.size());
        assert!(!pointer.is_null());
        TrackingAllocator.dealloc(pointer, tiny);
    }
    let measured = finish(baseline);
    assert_eq!(measured.retained_delta, 0);
    assert_eq!(measured.peak_delta, 32);
    assert_eq!(measured.allocated, 56);
    assert_eq!(measured.calls, 3);
}
