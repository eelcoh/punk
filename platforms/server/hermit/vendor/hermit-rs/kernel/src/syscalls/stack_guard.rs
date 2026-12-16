//! Guarded stacks and a stack-fault hook, for runtimes that end only the
//! request whose code ran out of stack (punk, ADR 0011 "Amendment: Hermit
//! x86-64"). Patch carried by punk on top of Hermit 0.13.2; see
//! `platforms/server/hermit/README.md`.
//!
//! - [`sys_alloc_guarded_stack`] maps a stack with reserved, never-mapped
//!   address space directly below it. The range is never handed out again.
//! - [`sys_set_stack_fault_hook`] registers one function that the `#PF`
//!   handler asks first. It runs on the faulting task's IST1 with interrupts
//!   off: it must not fault, take locks, allocate or log.

use core::sync::atomic::{AtomicUsize, Ordering};

use align_address::Align;
use free_list::PageLayout;
use memory_addresses::{PhysAddr, VirtAddr};

use crate::arch::mm::paging::{BasePageSize, PageSize, PageTableEntryFlags, PageTableEntryFlagsExt};
use crate::mm::{FrameAlloc, PageAlloc, PageRangeAllocator};

/// `fn(fault_address, error_code, &mut rip, &mut rsp) -> bool`: returns true
/// when the task should resume at the new `rip`/`rsp`.
pub type StackFaultHook = unsafe extern "C" fn(usize, u64, &mut u64, &mut u64) -> bool;

static HOOK: AtomicUsize = AtomicUsize::new(0);

/// The registered hook, if any.
pub(crate) fn stack_fault_hook() -> Option<StackFaultHook> {
	match HOOK.load(Ordering::Acquire) {
		0 => None,
		// SAFETY: only `sys_set_stack_fault_hook` stores a non-zero value, and
		// it stores a `StackFaultHook`.
		f => Some(unsafe { core::mem::transmute::<usize, StackFaultHook>(f) }),
	}
}

/// Maps `size` bytes (writable, no-execute) with `guard` bytes of reserved,
/// never-mapped address space directly below. Both are rounded up to pages.
/// Writes the lowest mapped address to `ret`. Returns 0, or `-ENOMEM`
/// (-12) / `-EINVAL` (-22). The stack is never freed.
#[hermit_macro::system]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sys_alloc_guarded_stack(size: usize, guard: usize, ret: *mut *mut u8) -> i32 {
	if ret.is_null() || size == 0 || guard == 0 {
		return -22;
	}
	let page = BasePageSize::SIZE as usize;
	let size = size.align_up(page);
	let guard = guard.align_up(page);
	let Some(total) = size.checked_add(guard) else {
		return -22;
	};
	let Ok(layout) = PageLayout::from_size(total) else {
		return -22;
	};
	let Ok(pages) = PageAlloc::allocate(layout) else {
		return -12;
	};
	let Ok(frame_layout) = PageLayout::from_size(size) else {
		return -22;
	};
	let Ok(frames) = FrameAlloc::allocate(frame_layout) else {
		// SAFETY: `pages` was just allocated and is not used.
		unsafe { PageAlloc::deallocate(pages) };
		return -12;
	};
	let stack = VirtAddr::from(pages.start()) + guard as u64;
	let mut flags = PageTableEntryFlags::empty();
	flags.normal().writable().execute_disable();
	crate::arch::mm::paging::map::<BasePageSize>(
		stack,
		PhysAddr::from(frames.start()),
		size / page,
		flags,
	);
	// SAFETY: `stack` is mapped writable for `size` bytes.
	unsafe { stack.as_mut_ptr::<u8>().write_bytes(0, size) };
	// SAFETY: checked non-null above.
	unsafe { *ret = stack.as_mut_ptr() };
	0
}

/// Registers the stack-fault hook. Only the first call succeeds (returns 0);
/// later calls return `-EBUSY` (-16), a null hook `-EINVAL` (-22).
#[hermit_macro::system]
#[unsafe(no_mangle)]
pub extern "C" fn sys_set_stack_fault_hook(hook: Option<StackFaultHook>) -> i32 {
	let Some(hook) = hook else {
		return -22;
	};
	match HOOK.compare_exchange(0, hook as usize, Ordering::AcqRel, Ordering::Acquire) {
		Ok(_) => 0,
		Err(_) => -16,
	}
}
