//! Freestanding front end for the browser example runner.
const std = @import("std");
const translate = @import("translate.zig");
const snapshot = @import("json_snapshot");

const allocator = std.heap.wasm_allocator;

const Source = struct { name: []const u8, source: []const u8 };
const package_sources = [_]Source{
    .{ .name = "Value", .source = snapshot.value },
    .{ .name = "Encode", .source = snapshot.encode },
};

export fn punk_alloc(len: usize) ?[*]u8 {
    return (allocator.alloc(u8, len) catch return null).ptr;
}

export fn punk_free(ptr: [*]u8, len: usize) void {
    allocator.free(ptr[0..len]);
}

// The worker copies this length-prefixed result before freeing it.
export fn punk_translate(ptr: [*]const u8, len: usize) ?[*]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return compile(arena.allocator(), ptr[0..len]) catch null;
}

fn compile(arena: std.mem.Allocator, source: []const u8) ![*]u8 {
    var modules: [package_sources.len + 1]Source = undefined;
    const resolver: translate.Resolver = .{ .ctx = null, .load = load };
    for (package_sources ++ [_]Source{.{ .name = "Example", .source = source }}, &modules) |input, *module| {
        var diagnostic: translate.Diagnostic = .{};
        const result = translate.translateWith(arena, input.source, &diagnostic, resolver) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseError => return encode(arena, .{ .module = input.name, .diagnostic = diagnostic }),
        };
        module.* = .{ .name = input.name, .source = result };
    }
    return encode(arena, .{ .modules = &modules });
}

fn load(_: ?*anyopaque, arena: std.mem.Allocator, imp: translate.Import) translate.Error!?*const translate.Interface {
    if (imp.package != null) return null;
    for (package_sources) |input| {
        if (std.mem.eql(u8, input.name, imp.module)) {
            const interface = try arena.create(translate.Interface);
            var diagnostic: translate.Diagnostic = .{};
            interface.* = try translate.punkInterface(arena, input.source, &diagnostic, null);
            return interface;
        }
    }
    return null;
}

fn encode(arena: std.mem.Allocator, value: anytype) ![*]u8 {
    const json = try std.json.Stringify.valueAlloc(arena, value, .{});
    const result = try allocator.alloc(u8, 4 + json.len);
    std.mem.writeInt(u32, result[0..4], @intCast(json.len), .little);
    @memcpy(result[4..], json);
    return result.ptr;
}
