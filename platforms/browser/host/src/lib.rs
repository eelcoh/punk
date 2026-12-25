//! Host of punk's `browser` platform: an `Element` app (ADR 0027) as a
//! WebAssembly module that the platform's DOM shim (`platforms/browser/shim`)
//! drives (#297).
//!
//! The module imports exactly one function, `env.punk_error(ptr, len)`, and
//! exports the contract the shim relies on:
//!
//! | Export | |
//! | --- | --- |
//! | `punk_abi() -> u32` | the contract's version, 1 |
//! | `punk_input(len) -> ptr` | room for `len` bytes of UTF-8 input |
//! | `punk_init() -> ptr` | the app's first step; where its output starts |
//! | `punk_step(kind) -> ptr` | the next step, for an event of `kind` described by the input |
//! | `punk_output_len() -> len` | the output's length in bytes |
//! | `punk_release()` | frees the output |
//! | `punk_live() -> count` | live host allocations, for tests |
//!
//! The app's state lives in the module between calls: the host keeps the
//! `Box` the app gives back and hands it to the next step. The input belongs
//! to the app from `punk_step` on (Roc frees it as any `Str`); the output
//! belongs to the host until `punk_release`. A crash calls `punk_error` with
//! the message and traps; the shim then shows the error and stops the app.
//! `roc_dbg` does nothing: a `dbg` only runs inside an `expect`.

#![cfg_attr(target_arch = "wasm32", no_std)]

pub mod heap;

/// The version of the contract above. The loader refuses any other.
pub const ABI: u32 = 1;

#[cfg(target_arch = "wasm32")]
mod module {
    use super::heap::{Fault, Grow, Heap};
    use core::arch::wasm32;
    use core::ptr::addr_of_mut;

    /// Roc's `Str` on wasm32: 12 bytes. A string of up to 11 bytes is stored
    /// in the struct itself ("small"), marked by the top bit of `length`.
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct RocStr {
        bytes: usize,
        capacity: usize,
        length: usize,
    }

    impl RocStr {
        const EMPTY: RocStr = RocStr {
            bytes: 0,
            capacity: 0,
            length: 1 << 31,
        };

        fn is_small(&self) -> bool {
            (self.length as isize) < 0
        }
    }

    /// What the platform's `init_for_host` and `step_for_host` give back:
    /// `{ out : Str, state : Box(State) }`.
    #[repr(C)]
    struct Out {
        out: RocStr,
        state: *mut u8,
    }

    unsafe extern "C" {
        /// The app's first step, through the platform's `main.roc`.
        fn roc_browser_init(unused: RocStr) -> Out;
        /// The next step: the state, what happened, and its description.
        fn roc_browser_step(state: *mut u8, kind: u8, input: RocStr) -> Out;
    }

    #[link(wasm_import_module = "env")]
    unsafe extern "C" {
        /// The one import: a crash's message, before the trap.
        fn punk_error(message: *const u8, len: usize);
    }

    /// The `isize` reference count in front of a heap string's bytes.
    const COUNT: usize = core::mem::size_of::<isize>();

    struct Memory;
    impl Grow for Memory {
        fn grow(&mut self, pages: usize) -> Option<usize> {
            match wasm32::memory_grow(0, pages) {
                usize::MAX => None,
                old => Some(old * 65536),
            }
        }
    }

    static mut HEAP: Heap = Heap::new();
    static mut INPUT: RocStr = RocStr::EMPTY;
    static mut OUTPUT: RocStr = RocStr::EMPTY;
    /// The app's state: null until `punk_init`.
    static mut STATE: *mut u8 = core::ptr::null_mut();

    fn heap() -> &'static mut Heap {
        // SAFETY: a module instance runs one call at a time on one thread.
        unsafe { &mut *addr_of_mut!(HEAP) }
    }

    fn fail(message: &str) -> ! {
        // SAFETY: `message` is valid for its length; the import copies it.
        unsafe { punk_error(message.as_ptr(), message.len()) };
        wasm32::unreachable()
    }

    fn fault(f: Fault) -> ! {
        fail(match f {
            Fault::OutOfMemory => "out of memory",
            Fault::TooLarge => "an allocation larger than the module's memory",
            Fault::BadAlignment => "an allocation aligned to more than 16 bytes",
            Fault::BadPointer => "a free of memory that is not allocated (a double free?)",
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_abi() -> u32 {
        super::ABI
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_input(len: usize) -> *mut u8 {
        // SAFETY: one call at a time (see `heap`).
        let input = unsafe { &mut *addr_of_mut!(INPUT) };
        if len == 0 {
            *input = RocStr::EMPTY;
            // Nothing is written; any non-null address will do.
            return addr_of_mut!(INPUT) as *mut u8;
        }
        if len > (isize::MAX as usize >> 1) - COUNT {
            fault(Fault::TooLarge);
        }
        let base = heap()
            .alloc(&mut Memory, len + COUNT, COUNT)
            .unwrap_or_else(|f| fault(f));
        // SAFETY: `base` holds `len + COUNT` bytes; the count says "one owner".
        unsafe { (base as *mut isize).write(1) };
        // A big string keeps its capacity shifted left by one: the low bit
        // marks a slice of another string.
        *input = RocStr {
            bytes: base + COUNT,
            capacity: len << 1,
            length: len,
        };
        (base + COUNT) as *mut u8
    }

    /// Keeps the output and the state of a step; where the output starts.
    fn keep(step: Out) -> *const u8 {
        // SAFETY: one call at a time; the old output was released or never set.
        unsafe {
            *addr_of_mut!(STATE) = step.state;
            let output = &mut *addr_of_mut!(OUTPUT);
            *output = step.out;
            if output.is_small() {
                output as *const RocStr as *const u8
            } else {
                output.bytes as *const u8
            }
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_init() -> *const u8 {
        // SAFETY: one call at a time.
        if !unsafe { *addr_of_mut!(STATE) }.is_null() {
            fail("the app was started already");
        }
        // SAFETY: an empty string is a valid argument.
        keep(unsafe { roc_browser_init(RocStr::EMPTY) })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_step(kind: u32) -> *const u8 {
        // SAFETY: one call at a time; the input and the state are handed to
        // the app here and never read again by the host (the app gives a new
        // state back).
        unsafe {
            let state = core::mem::replace(&mut *addr_of_mut!(STATE), core::ptr::null_mut());
            if state.is_null() {
                fail("a step before punk_init");
            }
            let input = core::mem::replace(&mut *addr_of_mut!(INPUT), RocStr::EMPTY);
            keep(roc_browser_step(state, kind as u8, input))
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_output_len() -> usize {
        // SAFETY: one call at a time.
        let output = unsafe { &*addr_of_mut!(OUTPUT) };
        if output.is_small() {
            (output.length >> 24) & 0x7f
        } else {
            output.length
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_release() {
        // SAFETY: one call at a time; after this the output is gone.
        let output = unsafe { core::mem::replace(&mut *addr_of_mut!(OUTPUT), RocStr::EMPTY) };
        if output.is_small() {
            return;
        }
        // A seamless slice of a larger string keeps the allocation's data
        // address, tagged with the low bit, where the capacity would be. This
        // follows RocStr in Roc's src/builtins/str.zig (`isSeamlessSlice`,
        // `getAllocationPtr`) and `encodeSliceAllocationPtr` with
        // SEAMLESS_SLICE_TAG in src/builtins/list.zig; a big string's own
        // capacity is shifted left by one, so its low bit is 0.
        // test/text-host checks a slice of the input is released.
        let data = if output.capacity & 1 == 1 {
            output.capacity & !1
        } else {
            output.bytes
        };
        if data == 0 {
            return;
        }
        // SAFETY: a heap string has its reference count right before its data.
        unsafe {
            let count = (data - COUNT) as *mut isize;
            match count.read() {
                0 => {} // A constant string of the app: never freed.
                1 => roc_dealloc((data - COUNT) as *mut u8, COUNT),
                n => count.write(n - 1),
            }
        }
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn punk_live() -> isize {
        heap().live()
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_alloc(size: usize, align: usize) -> *mut u8 {
        heap()
            .alloc(&mut Memory, size, align)
            .unwrap_or_else(|f| fault(f)) as *mut u8
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_dealloc(ptr: *mut u8, _align: usize) {
        heap().free(ptr as usize).unwrap_or_else(|f| fault(f))
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_realloc(ptr: *mut u8, size: usize, align: usize) -> *mut u8 {
        heap()
            .realloc(&mut Memory, ptr as usize, size, align)
            .unwrap_or_else(|f| fault(f)) as *mut u8
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_dbg(_message: *const u8, _len: usize) {}

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_expect_failed(message: *const u8, len: usize) {
        roc_crashed(message, len)
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn roc_crashed(message: *const u8, len: usize) {
        // SAFETY: Roc passes a message valid for `len` bytes.
        unsafe { punk_error(message, len) };
        wasm32::unreachable()
    }

    #[panic_handler]
    fn panic(_: &core::panic::PanicInfo) -> ! {
        fail("the browser host panicked")
    }
}
