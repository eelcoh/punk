const std = @import("std");
const tracking = @import("roc_host_tracking");
const allocator = std.heap.wasm_allocator;

extern fn roc_update(count: u64) callconv(.c) u64;

export fn update(count: u64) u64 {
    return roc_update(count);
}

export fn roc_alloc(length: usize, alignment: usize) *anyopaque {
    return tracking.alloc(allocator, length, alignment) orelse @trap();
}

export fn roc_dealloc(pointer: *anyopaque, alignment: usize) void {
    tracking.dealloc(allocator, pointer, alignment);
}

export fn roc_realloc(pointer: *anyopaque, length: usize, alignment: usize) *anyopaque {
    return tracking.realloc(allocator, pointer, length, alignment) orelse @trap();
}

export fn roc_dbg(_: [*]const u8, _: usize) void {}

export fn roc_expect_failed(_: [*]const u8, _: usize) void {
    @trap();
}

export fn roc_crashed(_: [*]const u8, _: usize) void {
    @trap();
}
