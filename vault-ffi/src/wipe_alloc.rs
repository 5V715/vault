// SPDX-License-Identifier: MIT
//! The library's global allocator ([`WipeOnFree`] over the system allocator)
//! wipes every heap block before it is freed or moved.
//!
//! Secrets are kept in `Zeroizing` buffers in this crate, but some copies are
//! out of its reach: UniFFI lifts a `Vec<u8>` (a CRK or manifest key from
//! Kotlin) by copying it out of the `RustBuffer` and freeing that, and frees
//! the `RustBuffer` of a returned secret when Kotlin has read it. With this
//! allocator those buffers, and any other freed block (plaintext vault values
//! in a session, TLS buffers), are zeroed before the memory is reused. The
//! cost is a write over every freed byte, and a `realloc` that always moves
//! (so that the old block is wiped too).

use std::alloc::{GlobalAlloc, Layout};

/// Wipes each block before handing it back to `A`.
pub(crate) struct WipeOnFree<A>(pub A);

/// Zeroes `len` bytes at `ptr` with volatile writes (a plain write right
/// before a free may be optimized away).
///
/// # Safety
/// `ptr` must be valid for writes of `len` bytes.
unsafe fn wipe(ptr: *mut u8, len: usize) {
    for i in 0..len {
        // SAFETY: in bounds per the caller's contract.
        unsafe { std::ptr::write_volatile(ptr.add(i), 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

// SAFETY: allocation is delegated to `A` unchanged; `dealloc` only writes
// within the block it is about to free; `realloc` is the trait's default
// (allocate, copy, `dealloc`), which upholds the contract by construction.
unsafe impl<A: GlobalAlloc> GlobalAlloc for WipeOnFree<A> {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller's contract is passed on.
        unsafe { self.0.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller's contract is passed on.
        unsafe { self.0.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: `ptr` is a live block of `layout.size()` bytes.
        unsafe {
            wipe(ptr, layout.size());
            self.0.dealloc(ptr, layout);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::sync::Mutex;

    use super::WipeOnFree;

    /// Forwards to the system allocator, recording each freed block's bytes
    /// as they were when it was handed back.
    #[derive(Default)]
    struct Probe(Mutex<Vec<Vec<u8>>>);

    unsafe impl GlobalAlloc for Probe {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            unsafe { System.alloc(layout) }
        }
        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            let seen = unsafe { std::slice::from_raw_parts(ptr, layout.size()) }.to_vec();
            self.0.lock().unwrap().push(seen);
            unsafe { System.dealloc(ptr, layout) }
        }
    }

    #[test]
    fn freed_and_moved_blocks_are_wiped() {
        let a = WipeOnFree(Probe::default());
        let small = Layout::from_size_align(48, 8).unwrap();
        let large = Layout::from_size_align(4096, 8).unwrap();
        unsafe {
            let p = a.alloc(small);
            p.write_bytes(0xAB, small.size());
            a.dealloc(p, small);
            // A block moved by realloc leaves no copy behind either.
            let p = a.alloc(small);
            p.write_bytes(0xCD, small.size());
            let q = a.realloc(p, small, large.size());
            assert_eq!(*q, 0xCD, "realloc keeps the contents");
            a.dealloc(q, large);
        }
        let seen = a.0.0.lock().unwrap();
        assert_eq!(seen.len(), 3);
        for block in seen.iter() {
            assert!(block.iter().all(|&b| b == 0), "freed unwiped");
        }
    }
}
