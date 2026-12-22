//! The canary of `test/memcheck.sh` (#354): frees one allocation of the Roc allocator twice.
//! Under valgrind this must fail. If it doesn't, the memory check no longer sees what the app
//! allocates (for example a static musl build, where valgrind sees no allocations at all).
//!
//! Ignored, because it corrupts the heap: only `test/memcheck.sh` runs it, under valgrind.

#[test]
#[ignore = "double free on purpose; run by test/memcheck.sh under valgrind only"]
fn memcheck_canary_double_free() {
    let data = punk_tui::roc_alloc(64, 8);
    // SAFETY: none: the second call frees `data` again, which is the point of this test.
    unsafe {
        punk_tui::roc_dealloc(data, 8);
        punk_tui::roc_dealloc(data, 8);
    }
}
