// Probe zig 0.17 for-loop multi-operand/multi-capture syntax.
// Each fn is an independent syntax candidate; `zig ast-check` shows which parse.

fn v1(items: []const u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x, i: usize| s += x + i;
    return s;
}

fn v2(items: []const u32) u32 {
    var s: u32 = 0;
    for (items) |x, i: usize| s += x + i;
    return s;
}

fn v3(items: []const u32) u32 {
    var s: u32 = 0;
    for (items) |x|, i: usize| s += x + i;
    return s;
}

fn v4(items: []const u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x|, i: usize| s += x + i;
    return s;
}

fn v5(items: []const u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x, i| s += x + i;
    return s;
}

const std = @import("std");

pub fn main() !void {
    const items = [_]u32{ 1, 2, 3 };
    std.debug.print("v1={}\n", .{v1(&items)});
    std.debug.print("v2={}\n", .{v2(&items)});
    std.debug.print("v3={}\n", .{v3(&items)});
    std.debug.print("v4={}\n", .{v4(&items)});
    std.debug.print("v5={}\n", .{v5(&items)});
}
