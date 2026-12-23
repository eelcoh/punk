//! The host's allocator: blocks in power-of-two size classes, each with a
//! 16-byte header that says its class. A freed block goes on its class's free
//! list and is used again for the next request of that class. Memory comes
//! from `grow` (wasm's `memory.grow` in the module) and is never given back:
//! wasm memory can't shrink, so the loader replaces an instance whose memory
//! grew too large (ADR 0007, amendment, "Bounds").
//!
//! A class is at least 16 bytes and at most 2 GiB, so a block costs at most
//! twice what was asked plus its header. Blocks are 16-aligned, which covers
//! every alignment Roc asks for on wasm32 (`Dec` and `I128` are the largest).

/// The header in front of every block.
pub const HEADER: usize = 16;
/// The alignment of every block.
pub const ALIGN: usize = 16;
const MIN_CLASS: u32 = 4; // 16 bytes
const CLASSES: usize = 32;
/// Marks a header, so a pointer that never came from here, or a block freed
/// twice, is caught instead of corrupting a free list.
const LIVE: u32 = 0x7075_6e6b; // "punk"
const FREE: u32 = 0x6672_6565; // "free"

/// Where new memory comes from: `pages` more pages of 64 KiB, returning the
/// address of the first new byte, or `None` when there is no more.
pub trait Grow {
    fn grow(&mut self, pages: usize) -> Option<usize>;
}

/// What went wrong; the module turns it into a trap after `punk_error`.
#[derive(Debug, PartialEq, Eq)]
pub enum Fault {
    OutOfMemory,
    TooLarge,
    BadAlignment,
    BadPointer,
}

pub struct Heap {
    free: [usize; CLASSES],
    next: usize,
    end: usize,
    live: isize,
}

impl Heap {
    pub const fn new() -> Self {
        Heap {
            free: [0; CLASSES],
            next: 0,
            end: 0,
            live: 0,
        }
    }

    /// How many blocks are allocated and not yet freed.
    pub fn live(&self) -> isize {
        self.live
    }

    pub fn alloc(
        &mut self,
        grow: &mut impl Grow,
        size: usize,
        align: usize,
    ) -> Result<usize, Fault> {
        if align > ALIGN {
            return Err(Fault::BadAlignment);
        }
        let class = class_of(size)?;
        let block = match self.free[class as usize] {
            0 => self.carve(grow, class)?,
            head => {
                // SAFETY: `head` is a free block of this class: its first word
                // (after the header) is the next free block of the class.
                unsafe {
                    self.free[class as usize] = read(head + HEADER);
                    head
                }
            }
        };
        // SAFETY: `block` is ours and at least HEADER + 2^class bytes long.
        unsafe {
            write32(block, LIVE);
            write32(block + 4, class);
        }
        self.live += 1;
        Ok(block + HEADER)
    }

    pub fn free(&mut self, ptr: usize) -> Result<(), Fault> {
        let block = self.check(ptr)?;
        // SAFETY: `check` found a live header at `block`.
        unsafe {
            let class = read32(block + 4);
            write32(block, FREE);
            write(ptr, self.free[class as usize]);
            self.free[class as usize] = block;
        }
        self.live -= 1;
        Ok(())
    }

    pub fn realloc(
        &mut self,
        grow: &mut impl Grow,
        ptr: usize,
        size: usize,
        align: usize,
    ) -> Result<usize, Fault> {
        let block = self.check(ptr)?;
        // SAFETY: `check` found a live header at `block`.
        let class = unsafe { read32(block + 4) };
        if class_of(size)? <= class {
            return Ok(ptr);
        }
        let new = self.alloc(grow, size, align)?;
        // SAFETY: both blocks are live and distinct; the old one holds
        // 2^class bytes, fewer than the new one.
        unsafe {
            core::ptr::copy_nonoverlapping(ptr as *const u8, new as *mut u8, 1usize << class)
        };
        self.free(ptr)?;
        Ok(new)
    }

    /// The header of the live block at `ptr`.
    fn check(&self, ptr: usize) -> Result<usize, Fault> {
        if ptr < HEADER || !ptr.is_multiple_of(ALIGN) || ptr > self.end {
            return Err(Fault::BadPointer);
        }
        let block = ptr - HEADER;
        // SAFETY: `block` is inside memory this heap was given.
        let (mark, class) = unsafe { (read32(block), read32(block + 4)) };
        if mark != LIVE || class < MIN_CLASS || class as usize >= CLASSES {
            return Err(Fault::BadPointer);
        }
        Ok(block)
    }

    /// A new block of `class` from the end of the heap, growing it if needed.
    fn carve(&mut self, grow: &mut impl Grow, class: u32) -> Result<usize, Fault> {
        let need = HEADER + (1usize << class);
        if self.end - self.next < need {
            let pages = need.div_ceil(65536);
            let start = grow.grow(pages).ok_or(Fault::OutOfMemory)?;
            if start != self.end {
                // The first growth, or memory that isn't next to ours: start there.
                self.next = start.next_multiple_of(ALIGN);
            }
            self.end = start + pages * 65536;
            if self.end - self.next < need {
                // Alignment ate into the new pages: one more.
                let more = grow.grow(1).ok_or(Fault::OutOfMemory)?;
                if more != self.end {
                    return Err(Fault::OutOfMemory);
                }
                self.end += 65536;
            }
        }
        let block = self.next;
        self.next += need;
        Ok(block)
    }
}

impl Default for Heap {
    fn default() -> Self {
        Self::new()
    }
}

fn class_of(size: usize) -> Result<u32, Fault> {
    let size = size.max(1 << MIN_CLASS);
    let class = usize::BITS - (size - 1).leading_zeros();
    if class as usize >= CLASSES || class > usize::BITS - 2 {
        return Err(Fault::TooLarge);
    }
    Ok(class)
}

unsafe fn read(at: usize) -> usize {
    unsafe { (at as *const usize).read() }
}
unsafe fn write(at: usize, value: usize) {
    unsafe { (at as *mut usize).write(value) }
}
unsafe fn read32(at: usize) -> u32 {
    unsafe { (at as *const u32).read() }
}
unsafe fn write32(at: usize, value: u32) {
    unsafe { (at as *mut u32).write(value) }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pages from a buffer of this process, like wasm memory.
    struct Pages {
        buf: Vec<u8>,
        used: usize,
    }
    impl Pages {
        fn new(pages: usize) -> Self {
            // One extra page so the start can be aligned to a page.
            Pages {
                buf: vec![0; (pages + 1) * 65536],
                used: 0,
            }
        }
        fn base(&self) -> usize {
            (self.buf.as_ptr() as usize).next_multiple_of(65536)
        }
    }
    impl Grow for Pages {
        fn grow(&mut self, pages: usize) -> Option<usize> {
            let start = self.base() + self.used * 65536;
            if start + pages * 65536 > self.buf.as_ptr() as usize + self.buf.len() {
                return None;
            }
            self.used += pages;
            Some(start)
        }
    }

    #[test]
    fn classes() {
        assert_eq!(class_of(0), Ok(4));
        assert_eq!(class_of(16), Ok(4));
        assert_eq!(class_of(17), Ok(5));
        assert_eq!(class_of(1 << 20), Ok(20));
        assert_eq!(class_of((1 << 20) + 1), Ok(21));
        assert_eq!(class_of(usize::MAX), Err(Fault::TooLarge));
    }

    #[test]
    fn blocks_are_aligned_reused_and_counted() {
        let mut pages = Pages::new(8);
        let mut heap = Heap::new();
        let a = heap.alloc(&mut pages, 10, 4).unwrap();
        let b = heap.alloc(&mut pages, 100, 16).unwrap();
        assert_eq!(a % ALIGN, 0);
        assert_eq!(b % ALIGN, 0);
        assert_eq!(heap.live(), 2);
        heap.free(a).unwrap();
        assert_eq!(heap.live(), 1);
        // The freed block comes back for the same class.
        assert_eq!(heap.alloc(&mut pages, 12, 1).unwrap(), a);
        heap.free(a).unwrap();
        heap.free(b).unwrap();
        assert_eq!(heap.live(), 0);
    }

    #[test]
    fn double_free_and_foreign_pointers_are_caught() {
        let mut pages = Pages::new(2);
        let mut heap = Heap::new();
        let a = heap.alloc(&mut pages, 8, 8).unwrap();
        heap.free(a).unwrap();
        assert_eq!(heap.free(a), Err(Fault::BadPointer));
        assert_eq!(heap.free(a + 16), Err(Fault::BadPointer));
        assert_eq!(heap.free(3), Err(Fault::BadPointer));
    }

    #[test]
    fn realloc_keeps_the_bytes() {
        let mut pages = Pages::new(8);
        let mut heap = Heap::new();
        let a = heap.alloc(&mut pages, 5, 1).unwrap();
        unsafe { core::ptr::copy_nonoverlapping(b"hello".as_ptr(), a as *mut u8, 5) };
        // Still fits its class: the same block.
        assert_eq!(heap.realloc(&mut pages, a, 16, 1).unwrap(), a);
        let b = heap.realloc(&mut pages, a, 1000, 1).unwrap();
        assert_ne!(a, b);
        assert_eq!(
            unsafe { core::slice::from_raw_parts(b as *const u8, 5) },
            b"hello"
        );
        assert_eq!(heap.live(), 1);
    }

    #[test]
    fn grows_for_large_blocks_and_fails_cleanly_when_full() {
        let mut pages = Pages::new(4);
        let mut heap = Heap::new();
        let big = heap.alloc(&mut pages, 100_000, 8).unwrap();
        assert_eq!(big % ALIGN, 0);
        assert_eq!(heap.alloc(&mut pages, 1 << 20, 8), Err(Fault::OutOfMemory));
        assert_eq!(heap.alloc(&mut pages, 4, 32), Err(Fault::BadAlignment));
        heap.free(big).unwrap();
        assert_eq!(heap.live(), 0);
    }
}
